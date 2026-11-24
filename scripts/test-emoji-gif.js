const fs = require('fs');
const vm = require('vm');
const assert = require('node:assert/strict');

// Extract Swift script from MaxWeb.swift
const source = fs.readFileSync(__dirname + '/../Sources/MessagingBridge/MaxWeb.swift', 'utf8')
  .split('static let script = #"""')[1]
  .split('"""#')[0];

// Read the relay.js resource
const resource = fs.readFileSync(__dirname + '/../Sources/MessagingBridge/Resources/relay.js', 'utf8');

// Host adapter strings (WebKit vs WebView2)
const swiftPost = 'const post = x => { try { window.webkit.messageHandlers.relay.postMessage(x); } catch (_) {} };';
const resourcePost = `const emitToHost = x => {
        if (window.chrome && window.chrome.webview && window.chrome.webview.postMessage) {
          window.chrome.webview.postMessage(x);
        } else if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.relay) {
          window.webkit.messageHandlers.relay.postMessage(x);
        }
      };
      const post = x => { try { emitToHost(x); } catch (_) {} };`;

// Verify that the Swift code and resource match outside the host adapters
assert.ok(source.includes(swiftPost), 'Expected the Swift WebKit adapter');
assert.ok(resource.includes(resourcePost), 'Expected both host adapters');
assert.equal(resource.replace(resourcePost, swiftPost).trim(), source.trim(), 'Relay logic must match outside the host adapter');

// Sandbox for the Swift script execution
const received = [];
const relayReceived = () => received.filter(x => x.kind !== 'debug');

class WS {
  constructor() {
    this.readyState = 1;
    this.handlers = {};
    this.sent = [];
    WS.last = this;
  }
  addEventListener(type, f) { (this.handlers[type] ||= []).push(f); }
  emit(frame) { for (const f of this.handlers.message || []) f({data: frame}); }
  close() { this.readyState = 3; for (const f of this.handlers.close || []) f(); }
  send(raw) { this.sent.push(raw); }
}

class FakeFormData { append() {} }
class FakeBlob { constructor() {} }

const sandbox = {
  location: { hostname: 'web.max.ru' },
  URL,
  TextDecoder,
  TextEncoder,
  atob: s => Buffer.from(s, 'base64').toString('binary'),
  Blob: FakeBlob,
  FormData: FakeFormData,
  fetch: async (_url, options) => ({
    status: 200,
    text: async () => options && options.headers ? '{"thumbhash":"AA=="}' : '{"photos":{"1":{"token":"PHOTO_TOKEN"}}}'
  }),
  window: {
    WebSocket: WS,
    webkit: {
      messageHandlers: {
        relay: {
          postMessage: x => received.push(x)
        }
      }
    }
  },
  setTimeout,
  clearTimeout
};

vm.runInNewContext(source, sandbox);

const ws = new sandbox.window.WebSocket('wss://api.oneme.ru/websocket');
ws.addEventListener('message', () => {}); // simulate MAX web client handler
const relay = sandbox.window.familyRelay;
const t = relay.__test;
const parse = raw => t.parse(raw);
const emit = (cmd, seq, opcode, payload) => ws.emit(t.frame(cmd, seq, opcode, payload));
const sentOf = opcode => ws.sent.map(parse).filter(f => f && f.cmd === 0 && f.opcode === opcode);

// Helper to send a text message
const message = (chat, text, time = 2000, extra = {}) => {
  const id = (message.next = (message.next || 100) + 1);
  return () => emit(0, 0, 128, { chatId: chat, message: { id, sender: 5, text, time, ...extra } });
};

(async () => {
  relay.chat = '-100';
  relay.since = 1000;
  relay.enabled = true;

  // 1. Emoji and smiley text pass through unchanged
  message('-100', 'Hello 👋😀👍', 2000)();
  await new Promise(r => setTimeout(r, 2200));
  const lastText = relayReceived().pop();
  assert.equal(lastText.text, 'Hello 👋😀👍', 'emoji/smiley text must pass through unchanged');

  // 2. Multiple smileys
  message('-100', '🙂😃😄😁😆😅🤣', 2000)();
  await new Promise(r => setTimeout(r, 2200));
  const lastText2 = relayReceived().pop();
  assert.equal(lastText2.text, '🙂😃😄😁😆😅🤣', 'multiple smileys must pass through unchanged');

  // 3. GIF as a file
  message('-100', '', 2000, { attaches: [{ _type: 'FILE', url: 'https://example.com/animation.gif', name: 'anim.gif' }] })();
  await new Promise(r => setTimeout(r, 2200));
  const fileMessage = relayReceived().pop();
  assert.equal(fileMessage.media[0].kind, 'file', 'GIF as FILE must be delivered as file media');
  assert.equal(fileMessage.media[0].url, 'https://example.com/animation.gif');
  assert.equal(fileMessage.media[0].name, 'anim.gif');

  // 4. GIF as a video (same handling as regular video)
  message('-100', 'gif-video', 2000, { attaches: [{ _type: 'VIDEO', videoId: 18162518875937, token: 'gif_token' }] })();
  const videoRequest = sentOf(83).at(-1);
  assert.ok(videoRequest, 'video source request must be sent for GIF-as-video');
  assert.equal(String(videoRequest.payload.videoId), '18162518875937');
  emit(1, videoRequest.seq, 83, { MP4_720: 'https://example.com/animation.gif' });
  await new Promise(r => setTimeout(r, 2200));
  const videoMessage = relayReceived().pop();
  assert.equal(videoMessage.media[0].kind, 'video', 'GIF as VIDEO must be delivered as video media');
  assert.equal(videoMessage.media[0].url, 'https://example.com/animation.gif');

  // 5. No emoji stripping in text
  message('-100', 'Привет 🚀✈️🌍', 2000)();
  await new Promise(r => setTimeout(r, 2200));
  const lastText3 = relayReceived().pop();
  assert.equal(lastText3.text, 'Привет 🚀✈️🌍', 'unicode text with emojis must pass through unchanged');

  console.log('Emoji, smiley and GIF transfer tests passed.');
  ws.close();
  assert.equal(relay.enabled, false);
  assert.equal(relayReceived().at(-1).kind, 'disconnected');
})().catch(error => {
  console.error(error);
  process.exit(1);
});