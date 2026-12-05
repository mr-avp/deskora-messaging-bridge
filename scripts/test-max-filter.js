const fs = require('fs');
const vm = require('vm');
const assert = require('node:assert/strict');
const source = fs.readFileSync(__dirname + '/../Sources/MessagingBridge/MaxWeb.swift', 'utf8').split('static let script = #"""')[1].split('"""#')[0];
const resource = fs.readFileSync(__dirname + '/../Sources/MessagingBridge/Resources/relay.js', 'utf8');
// Windows WebView2 and macOS WebKit use different host postMessage adapters.
const hostAdapter = `const emitToHost = x => {
        if (window.chrome && window.chrome.webview && window.chrome.webview.postMessage) {
          window.chrome.webview.postMessage(x);
        } else if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.relay) {
          window.webkit.messageHandlers.relay.postMessage(documentGeneration === null ? x : {...x, documentGeneration});
        }
      };
      const post = x => { try { emitToHost(x); } catch (_) {} };`;
assert.ok(source.includes(hostAdapter), 'Expected both host adapters in the Swift copy');
assert.ok(resource.includes(hostAdapter), 'Expected both host adapters in the resource copy');
assert.equal(resource.trim(), source.trim(), 'Relay logic must match in both copies');
const received = [];
const relayReceived = () => received.filter(x => x.kind !== 'debug');
class WS {
  constructor() { this.readyState = 1; this.handlers = {}; this.sent = []; WS.last = this; }
  addEventListener(type, f) { (this.handlers[type] ||= []).push(f); }
  emit(frame) { for (const f of this.handlers.message || []) f({data:frame}); }
  close() { this.readyState = 3; for (const f of this.handlers.close || []) f(); }
  send(raw) { this.sent.push(raw); }
}
class FakeFormData { append() {} }
class FakeBlob { constructor() {} }
const sandbox = {location:{hostname:'web.max.ru'}, URL, AbortController, TextDecoder, TextEncoder, atob: s => Buffer.from(s,'base64').toString('binary'), Blob: FakeBlob, FormData: FakeFormData, fetch: async (_url, options) => ({status:200, headers: {get: () => null}, text: async () => options && options.headers ? '{"thumbhash":"AA=="}' : '{"photos":{"1":{"token":"PHOTO_TOKEN"}}}'}), window:{WebSocket:WS, webkit:{messageHandlers:{relay:{postMessage:x=>received.push(x)}}}}, setTimeout, clearTimeout};
for (const webKit of [true, false]) {
  const events = [];
  const postMessage = event => events.push(event);
  const window = webKit
    ? {WebSocket: WS, webkit: {messageHandlers: {relay: {postMessage}}}}
    : {WebSocket: WS, chrome: {webview: {postMessage}}};
  vm.runInNewContext(`{ const bridgeDocumentGeneration = 'current-document'; ${source} }`, {...sandbox, window});
  assert.equal(window.familyRelay.documentGeneration, 'current-document');
  assert.equal(events[0].kind, 'debug');
  assert.equal(events[0].documentGeneration, webKit ? 'current-document' : undefined);
}
vm.runInNewContext(source, sandbox);
const ws = new sandbox.window.WebSocket('wss://api.oneme.ru/websocket');
ws.addEventListener('message', () => {}); // simulate MAX web client handler
const relay = sandbox.window.familyRelay;
const t = relay.__test;
const parse = raw => t.parse(raw);
const emit = (cmd, seq, opcode, payload) => ws.emit(t.frame(cmd, seq, opcode, payload));
const sentOf = opcode => ws.sent.map(parse).filter(f => f && f.cmd === 0 && f.opcode === opcode);
const message = (chat, text, time=2000, extra={}) => { const id = (message.next = (message.next || 100) + 1); return () => emit(0, 0, 128, {chatId:chat,message:{id,sender:5,text,time,...extra}}); };

async function testAudioObservation() {
  const makeObservation = () => {
    const events = [];
    let elapsed = 0;
    let timer;
    const window = {WebSocket:WS, webkit:{messageHandlers:{relay:{postMessage:x=>events.push(x)}}}};
    vm.runInNewContext(`{ const bridgeObserveMaxAudio = true; ${source} }`, {
      location:{hostname:'web.max.ru'}, URL, TextDecoder, TextEncoder, Blob, ArrayBuffer, window,
      performance:{now:()=>elapsed},
      setTimeout: (fn, delay) => { assert.equal(delay, 120000); timer = fn; return 1; },
      clearTimeout: () => { timer = undefined; }
    });
    const other = new window.WebSocket('wss://other.max.ru/websocket');
    const socket = new window.WebSocket('wss://api.oneme.ru/websocket');
    return {
      window, socket, other, events,
      codes: () => events.map(e => e.event),
      advance: ms => { elapsed += ms; },
      fireTimer: () => timer()
    };
  };
  const target = '-765432101234567';
  const raw = {id:123456987, sender:{name:'PRIVATE_PERSON'}, text:'PRIVATE_TEXT',
    attaches:[{_type:'AUDIO', audioId:9876543210, duration:1250,
      wave: vm.runInContext('new Uint8Array([231, 232, 233])', sandbox),
      token:'PRIVATE_TOKEN', url:'https://PRIVATE_URL', name:'PRIVATE_FILENAME',
      error:'PRIVATE_ERROR', PRIVATE_FIELD:'PRIVATE_VALUE'}]};
  const frame = (chat, msg = raw) => t.frame(0, 0, 128, {chatId:chat, message:msg});
  const auth = t.frame(1, 100, 23, {token:'PRIVATE_AUTH', chats:[{id:target, title:'PRIVATE_TITLE'}]});
  const capture = makeObservation();
  capture.socket.emit(frame(target));
  capture.socket.emit(auth);
  capture.socket.emit(frame(target));
  assert.deepEqual(capture.codes(), ['SOCKET_READY']);
  capture.window.armBridgeAudioObservation(target);
  capture.window.armBridgeAudioObservation('111');
  capture.other.emit(frame(target));
  capture.socket.emit(frame('111'));
  capture.socket.emit(frame(target, {attaches:[{_type:'FILE'}]}));
  assert.deepEqual(capture.codes(), ['SOCKET_READY', 'READY']);
  capture.socket.emit(frame(BigInt(target)));
  capture.socket.emit(frame(target));
  capture.socket.close();
  assert.deepEqual(capture.codes(), ['SOCKET_READY', 'READY', 'CAPTURED']);
  const output = JSON.stringify(capture.events);
  assert.deepEqual(JSON.parse(output).at(-1), {
    kind:'audio-observation', event:'CAPTURED', attachmentField:'attaches',
    fields:{_type:{type:'string'}, audioId:{type:'number'}, duration:{type:'number', duration:1250},
      wave:{type:'bin', length:3}, token:{type:'string'}, url:{type:'string'}}
  });
  for (const secret of [target, 'PRIVATE', '123456987', '9876543210', '231', '232', '233']) {
    assert.ok(!output.includes(secret), 'diagnostic bridge payload contains a private value');
  }
  assert.equal(capture.window.familyRelay, undefined);
  assert.equal(capture.socket.send, WS.prototype.send);
  assert.deepEqual(capture.socket.sent, []);
  assert.deepEqual(capture.other.sent, []);

  for (const expire of [obs => obs.fireTimer(), obs => { obs.advance(120000); obs.socket.emit(frame(target)); }]) {
    const obs = makeObservation();
    obs.socket.emit(auth);
    obs.window.armBridgeAudioObservation(target);
    expire(obs);
    obs.socket.emit(frame(target));
    obs.window.armBridgeAudioObservation(target);
    assert.deepEqual(obs.codes(), ['SOCKET_READY', 'READY', 'EXPIRED']);
    assert.deepEqual(obs.socket.sent, []);
  }

  const blob = makeObservation();
  blob.socket.emit(new Blob([auth]));
  await new Promise(setImmediate);
  blob.socket.emit(new Blob([frame(target)]));
  blob.window.armBridgeAudioObservation(target);
  await new Promise(setImmediate);
  assert.deepEqual(blob.codes(), ['SOCKET_READY', 'READY'], 'a pre-arm Blob remains ineligible');
  blob.socket.emit(new Blob([frame(target)]));
  await new Promise(setImmediate);
  assert.deepEqual(blob.codes(), ['SOCKET_READY', 'READY', 'CAPTURED']);
  assert.deepEqual(blob.socket.sent, []);
}

async function testVoiceIDRange() {
  const tick = () => new Promise(setImmediate);
  const maxSafe = BigInt(Number.MAX_SAFE_INTEGER);
  const voiceResponse = {status:200, headers:{get:() => null}, text:async () => '{}'};
  const videoResponse = {status:200, text:async () => '{}'};
  const setup = () => {
    let now = 0;
    const events = [];
    const timers = new Map();
    const window = {WebSocket:WS, webkit:{messageHandlers:{relay:{postMessage:x=>events.push(x)}}}};
    vm.runInNewContext(source, {
      ...sandbox, window, performance:{now:() => now},
      fetch: async url => url.endsWith('/voice') ? voiceResponse : {...videoResponse, headers: {get: () => null}},
      setTimeout: fn => { const id = Symbol(); timers.set(id, fn); return id; },
      clearTimeout: id => timers.delete(id)
    });
    const socket = new window.WebSocket('wss://api.oneme.ru/websocket');
    const other = new window.WebSocket('wss://api.oneme.ru/websocket');
    const relay = window.familyRelay;
    const emit = (cmd, seq, op, payload) => socket.emit(t.frame(cmd, seq, op, payload));
    emit(1, 0, 23, {});
    relay.chat = '-100';
    relay.enabled = true;
    return {
      relay, events, socket, other, emit,
      advance: ms => { now += ms; },
      expireRequests: () => { for (const [id, callback] of timers) { timers.delete(id); callback(); } },
      last: () => parse(socket.sent.at(-1)),
      codes: () => events.filter(e => e.code?.startsWith('voiceIDRange')).map(e => e.code),
      send: (kind = 'voice') => relay.sendMedia('-100', kind, 'cHJpdmF0ZWJ5dGVz', 'PRIVATE_TEXT', 'PRIVATE_FILENAME'),
      ack: (seq, videoId, kind = 'voice') => emit(1, seq, 82, {
        info:[{videoId, url:'https://upload.example/private/' + kind, token:'PRIVATE_TOKEN'}]
      })
    };
  };

  for (const [id, range, outcome] of [
    [maxSafe, 'AtOrBelowSafeMax', 'Accepted'],
    [maxSafe + 1n, 'AboveSafeMax', 'Rejected'],
    [maxSafe + 2n, 'AboveSafeMax', 'Timeout'],
    [-maxSafe - 2n, 'AtOrBelowSafeMax', 'Accepted']
  ]) {
    const f = setup();
    assert.equal(f.relay.armVoiceIDRange(), true);
    assert.equal(f.relay.armVoiceIDRange(), false);
    const first = f.send();
    const registration = f.last();
    const concurrent = f.send();
    const otherRegistration = f.last();
    f.ack(otherRegistration.seq, 41);
    await tick();
    f.emit(1, f.last().seq, 64, {});
    await concurrent;
    assert.deepEqual(f.codes(), ['voiceIDRangeArmed'], 'another voice cannot claim the diagnostic');

    f.other.emit(t.frame(1, registration.seq, 82, {
      info:[{videoId:41, url:'https://upload.example/private/voice', token:'PRIVATE_TOKEN'}]
    }));
    await tick();
    assert.deepEqual(f.codes(), ['voiceIDRangeArmed'], 'a different socket cannot settle the registration');
    f.ack(registration.seq, id);
    await tick();
    const send = f.last();
    assert.equal(send.opcode, 64);
    assert.equal(BigInt(send.payload.message.attaches[0].audioId), id, 'registration must retain the exact ID');
    assert.deepEqual(f.codes(), ['voiceIDRangeArmed', 'voiceIDRange' + range]);
    f.other.emit(t.frame(1, send.seq, 64, {message:{id:'PRIVATE_MESSAGE_ID'}}));
    f.emit(1, send.seq, 82, {});
    await tick();
    assert.deepEqual(f.codes(), ['voiceIDRangeArmed', 'voiceIDRange' + range], 'only the matching opcode and socket can settle the send');
    if (outcome === 'Accepted') {
      f.emit(1, send.seq, 64, {message:{id:'PRIVATE_MESSAGE_ID'}});
      await first;
    } else if (outcome === 'Rejected') {
      f.emit(3, send.seq, 64, {error:'PRIVATE_ERROR', error_code:'PRIVATE_CODE'});
      await assert.rejects(first, /rejected/);
    } else {
      f.expireRequests();
      await assert.rejects(first, /timeout/);
    }
    assert.deepEqual(f.codes(), ['voiceIDRangeArmed', 'voiceIDRange' + range, 'voiceIDRangeSend' + outcome]);
    assert.equal(f.socket.sent.map(parse).filter(frame => frame.opcode === 64).length, 2);
    const output = JSON.stringify(f.events);
    for (const secret of ['PRIVATE', 'https://', 'cHJpdmF0ZWJ5dGVz', String(id)]) {
      assert.ok(!output.includes(secret), 'diagnostic leaked a fixture value');
    }
    for (const event of f.events.filter(e => e.code?.startsWith('voiceIDRange'))) {
      assert.deepEqual(Object.keys(event).sort(), ['code','kind','stage']);
    }
  }

  const unsafeNumber = setup();
  unsafeNumber.relay.armVoiceIDRange();
  const inexact = unsafeNumber.send();
  unsafeNumber.ack(unsafeNumber.last().seq, Number(maxSafe + 2n));
  await tick();
  unsafeNumber.emit(1, unsafeNumber.last().seq, 64, {});
  await inexact;
  assert.deepEqual(unsafeNumber.codes(), ['voiceIDRangeArmed', 'voiceIDRangeSendAccepted']);

  const idle = setup();
  idle.relay.armVoiceIDRange();
  idle.advance(120000);
  const pastDeadline = idle.send();
  idle.ack(idle.last().seq, maxSafe + 1n);
  await tick();
  idle.emit(1, idle.last().seq, 64, {});
  await pastDeadline;
  assert.deepEqual(idle.codes(), ['voiceIDRangeArmed']);

  const expired = setup();
  assert.equal(expired.relay.armVoiceIDRange(), true);
  const video = expired.send('video');
  expired.ack(expired.last().seq, maxSafe + 1n, 'video');
  await tick();
  expired.emit(0, 0, 136, {videoId: maxSafe + 1n});
  await tick();
  const videoSend = expired.last();
  assert.equal(videoSend.payload.message.attaches[0]._type, 'VIDEO');
  expired.emit(1, videoSend.seq, 64, {});
  await video;

  const voice = expired.send();
  expired.ack(expired.last().seq, maxSafe);
  await tick();
  const voiceSend = expired.last();
  expired.advance(120000);
  expired.emit(1, voiceSend.seq, 64, {});
  await voice;
  const lateVoice = expired.send();
  expired.ack(expired.last().seq, maxSafe + 1n);
  await tick();
  expired.emit(1, expired.last().seq, 64, {});
  await lateVoice;
  assert.deepEqual(expired.codes(), ['voiceIDRangeArmed', 'voiceIDRangeAtOrBelowSafeMax']);
  assert.equal(expired.relay.armVoiceIDRange(), false);
}

(async () => {
  await testAudioObservation();
  await testVoiceIDRange();
  assert.ok(relay, 'bridge state is missing');
  const decoded = t.decode(t.encode({a:-68062790150799,b:[1,'x'],c:{d:true}}));
  assert.equal(decoded.a, -68062790150799);
  assert.equal(JSON.stringify(decoded.b), '[1,"x"]');
  assert.equal(decoded.c.d, true);

  relay.chat = '-100'; relay.since=1000;
  const disabledCount = relayReceived().length;
  message('-100','disabled')(); assert.equal(relayReceived().length,disabledCount);
  relay.enabled = true;
  message('123','private code 123456')(); assert.equal(relayReceived().length,disabledCount);
  message('-100','old',500)(); assert.equal(relayReceived().length,disabledCount);
  message('-100','echo\u2063семейный-мост\u2063')(); assert.equal(relayReceived().length,disabledCount);
  message('-100','edited',2000,{status:'EDITED',updateTime:3000})(); assert.equal(relayReceived().length,disabledCount);
  message('-100','family')(); await new Promise(r => setTimeout(r, 2200)); assert.equal(relayReceived().length,disabledCount+1); assert.equal(relayReceived().at(-1).text,'family');

  emit(1, 0, 19, {token:'SECRET',contacts:[{id:5,names:[{name:'Анна',type:'CUSTOM'}]}],chats:[{id:-100,type:'CHAT',title:'test_max',lastMessage:{text:'DO NOT EXPORT'}},{id:123,type:'DIALOG',title:'PRIVATE'}]});
  assert.equal(relayReceived().at(-1).kind,'ready');
  assert.equal(relayReceived().at(-1).groups.length,1);
  message('-100','от участника')();
  await new Promise(r => setTimeout(r, 0));
  assert.equal(relayReceived().at(-1).sender,'Анна', 'MAX sender must use the contact name from login');
  message('-100','от неизвестного',2000,{sender:999})();
  await new Promise(r => setTimeout(r, 2200));
  assert.equal(relayReceived().at(-1).sender,'Участник MAX');

  const photoURL = 'https://i.oneme.ru/i?r=test&expires=1';
  message('-100','',2000,{attaches:[{_type:'PHOTO',baseUrl:photoURL}]})();
  await new Promise(r => setTimeout(r, 0));
  assert.equal(JSON.stringify(relayReceived().at(-1).media),JSON.stringify([{kind:'photo',url:photoURL}]));
  const ignoredCount = relayReceived().length;
  message('-100','',2000,{attaches:[{_type:'CONTROL',event:'title'}]})();
  await new Promise(r => setTimeout(r, 0));
  assert.equal(relayReceived().length,ignoredCount,'non-media attaches must be ignored');

  // A forwarded channel post can keep its payload in link.message (FORWARD)
  // while the outer message carries only the origin. The connected chat and
  // the outer message ID still drive the pair allowlist and dedupe.
  const beforeForwardText = relayReceived().length;
  const forwardedText = message('-100','',2000,{link:{type:'FORWARD',chatId:-200,chatName:'Канал',message:{id:701,text:'пост из канала'}}});
  forwardedText();
  await new Promise(r => setTimeout(r, 0));
  assert.equal(relayReceived().length, beforeForwardText + 1, 'forwarded text must be relayed');
  assert.equal(relayReceived().at(-1).chat, '-100');
  assert.equal(relayReceived().at(-1).text, 'пост из канала');
  assert.equal(relayReceived().at(-1).sender, 'Анна', 'the outer sender stays the author');
  forwardedText();
  await new Promise(r => setTimeout(r, 0));
  assert.equal(relayReceived().length, beforeForwardText + 1, 'forwarded message deduped by outer chat/id');

  const beforeForwardMedia = relayReceived().length;
  message('-100','',2000,{link:{type:'FORWARD',chatId:-200,message:{id:702,text:'подпись из канала',attaches:[{_type:'PHOTO',baseUrl:photoURL}]}}})();
  await new Promise(r => setTimeout(r, 0));
  assert.equal(relayReceived().length, beforeForwardMedia + 1, 'forwarded caption/media must be relayed');
  assert.equal(relayReceived().at(-1).text, 'подпись из канала');
  assert.equal(JSON.stringify(relayReceived().at(-1).media), JSON.stringify([{kind:'photo',url:photoURL}]));

  const beforeForwardFile = relayReceived().length;
  message('-100','',2000,{link:{type:'FORWARD',chatId:-200,message:{id:703,attaches:[{_type:'FILE',fileId:91,name:'doc.pdf',mimeType:'application/pdf'}]}}})();
  await new Promise(r => setTimeout(r, 0));
  const forwardFileRequest = sentOf(88).at(-1);
  assert.ok(forwardFileRequest, 'forwarded file must resolve by id');
  assert.equal(String(forwardFileRequest.payload.chatId), '-200', 'file lookup uses the origin chat');
  assert.equal(String(forwardFileRequest.payload.messageId), '703', 'file lookup uses the origin message id');
  emit(1, forwardFileRequest.seq, 88, {url:'https://media.example/forwarded.pdf'});
  await new Promise(r => setTimeout(r, 0));
  assert.equal(relayReceived().length, beforeForwardFile + 1);
  assert.equal(JSON.stringify(relayReceived().at(-1).media),
    JSON.stringify([{kind:'file',url:'https://media.example/forwarded.pdf',name:'doc.pdf',mime:'application/pdf'}]));

  message('-100','видео',2000,{attaches:[{_type:'VIDEO',videoId:18162518875937,token:'tok'}]})();
  const videoRequest = sentOf(83).at(-1);
  assert.ok(videoRequest,'video source request was not sent');
  assert.equal(String(videoRequest.payload.videoId),'18162518875937');
  emit(1,videoRequest.seq,83,{MP4_720:'https://maxvd.example/video.mp4'});
  await new Promise(r => setTimeout(r, 0));
  assert.equal(relayReceived().at(-1).text,'видео');
  assert.equal(JSON.stringify(relayReceived().at(-1).media),JSON.stringify([{kind:'video',url:'https://maxvd.example/video.mp4'}]));
  const groupsRequest = sentOf(53)[0];
  assert.ok(groupsRequest, 'GET_CHATS request was not sent');
  assert.ok(groupsRequest.seq >= -32768 && groupsRequest.seq <= 32767, 'request seq does not fit int16');
  emit(1, groupsRequest.seq, 53, {chats:[{id:-100,type:'CHAT',title:'test_max'},{id:-200,type:'CHAT',title:'other'},{id:123,type:'DIALOG',title:'PRIVATE'}]});
  await new Promise(r => setTimeout(r, 0));
  const groups = relayReceived().filter(x => x.kind === 'groups').at(-1);
  assert.ok(groups, 'group refresh did not reach Swift');
  assert.equal(groups.groups.length,2);

  emit(1, 0, 23, {chats:[{id:-100,type:'CHAT',title:'test_max'}]});
  assert.equal(relayReceived().at(-1).kind,'ready', 'restored LOGIN_BY_TOKEN(23) must also mark ready');
  emit(1, 0, 53, {chats:[{id:-100,type:'CHAT',title:'test_max'}]});
  assert.equal(relayReceived().filter(x => x.kind === 'groups').at(-1).groups.length,2, 'partial GET_CHATS response must not drop known groups');

  const sending = relay.send('-100','hello');
  const sendFrame = sentOf(64)[0];
  assert.ok(sendFrame, 'MSG_SEND request was not sent');
  assert.ok(sendFrame.seq >= -32768 && sendFrame.seq <= 32767, 'seq is outside the protocol range');
  assert.equal(sendFrame.payload.chatId, -100);
  assert.equal(sendFrame.payload.message.text, 'hello');
  emit(1, sendFrame.seq, 64, {chatId:-100,message:{id:7,time:3000,text:'hello'}});
  assert.equal(await sending, true);
  const afterOwnSend = relayReceived().length;
  emit(0, 0, 128, {chatId:'-100',message:{id:7,sender:5,text:'эхо собственного ответа',time:3000}});
  assert.equal(relayReceived().length, afterOwnSend, 'our own acknowledged MAX message must not be echoed back');

  const sendingPhoto = relay.sendMedia('-100','photo',Buffer.from('img').toString('base64'),'фото','photo.jpg');
  const photoURLRequest = sentOf(80).at(-1);
  assert.ok(photoURLRequest,'photo upload URL request was not sent');
  emit(1,photoURLRequest.seq,80,{url:'https://upload.example/photo'});
  await new Promise(r => setTimeout(r, 0));
  const photoSend = sentOf(64).at(-1);
  assert.equal(photoSend.payload.message.attaches[0]._type,'PHOTO');
  assert.equal(photoSend.payload.message.attaches[0].photoToken,'PHOTO_TOKEN');
  emit(1,photoSend.seq,64,{message:{id:8}});
  assert.equal(await sendingPhoto,true);

  // Synthetic fixtures below carry no live data: only fixed stage codes.
  const stageStart = received.length;
  const sendingVideo = relay.sendMedia('-100','video',Buffer.from('vid').toString('base64'),'видео','video.mp4');
  const videoURLRequest = sentOf(82).at(-1);
  assert.ok(videoURLRequest,'video upload URL request was not sent');
  emit(1,videoURLRequest.seq,82,{info:[{url:'https://upload.example/video',videoId:42,token:'VIDEO_TOKEN'}]});
  await new Promise(r => setTimeout(r, 0));
  emit(0,0,136,{videoId:42});
  await new Promise(setImmediate);
  const videoSend = sentOf(64).at(-1);
  assert.equal(videoSend.payload.message.attaches[0]._type,'VIDEO');
  assert.equal(String(videoSend.payload.message.attaches[0].videoId),'42');
  assert.equal(videoSend.payload.message.attaches[0].token,'VIDEO_TOKEN');
  emit(1,videoSend.seq,64,{message:{id:9}});
  assert.equal(await sendingVideo,true);
  const mediaStages = (from, to) => received.slice(from, to)
    .filter(x => x.kind === 'debug' && x.stage === 'media').map(x => x.code);
  assert.deepEqual(mediaStages(stageStart, received.length),
    ['uploadRegistered','uploaded','videoProcessingConfirmed','attachBuilt','sendAccepted'],
    'video_note/VIDEO upload must report each boundary with fixed codes');

  const failStart = received.length;
  const originalFetch = sandbox.fetch;
  sandbox.fetch = async () => ({status: 500, text: async () => ''});
  const failingUpload = relay.sendMedia('-100','video',Buffer.from('bad').toString('base64'),'','clip.mp4');
  const badAck = sentOf(82).at(-1);
  emit(1,badAck.seq,82,{info:[{url:'https://upload.example/bad',videoId:43,token:'BAD'}]});
  await assert.rejects(failingUpload, /video upload failed/);
  sandbox.fetch = originalFetch;
  assert.deepEqual(mediaStages(failStart, received.length),
    ['uploadRegistered','uploadFailed'],
    'a rejected raw upload must stop the stage chain at uploadFailed');

  // FILE completion uses the exact registered ID and socket. POST and push
  // are independent, so drive both arrival orders and test each failure gate.
  const fileId = 9007199254740993n;
  const otherSocket = new sandbox.window.WebSocket('wss://api.oneme.ru/websocket');
  const fileResponse = (status, headers = {}, body = '') => ({
    status, headers: {get: key => headers[key] ?? null}, text: async () => body
  });
  const startFile = () => {
    const sends = sentOf(64).length;
    const from = received.length;
    const done = relay.sendMedia('-100','file','T2dnUw==','','PRIVATE_FILENAME.ogg','audio/ogg');
    const registration = sentOf(87).at(-1);
    const ack = t.frame(1, registration.seq, 87, {
      info: [{fileId, url:'https://upload.example/PRIVATE_PATH', token:'PRIVATE_REGISTRATION'}]
    });
    otherSocket.emit(ack);
    ws.emit(ack);
    return {sends, done, stages: () => mediaStages(from, received.length)};
  };
  const tickFile = () => new Promise(setImmediate);
  const acceptFile = async attempt => {
    await tickFile();
    assert.equal(sentOf(64).length, attempt.sends + 1);
    const send = sentOf(64).at(-1);
    assert.deepEqual({...send.payload.message.attaches[0]}, {_type:'FILE', fileId});
    otherSocket.emit(t.frame(3, send.seq, 64, {error:'PRIVATE_OTHER_SOCKET'}));
    emit(1, send.seq, 64, {message:{id:9}});
    assert.equal(await attempt.done, true);
    assert.deepEqual(attempt.stages(), ['uploadRegistered','uploaded','fileProcessingConfirmed','attachBuilt','sendAccepted']);
  };

  sandbox.fetch = async () => fileResponse(200, {}, '{"token":"PRIVATE_COMPLETION"}');
  const postFirst = startFile();
  await tickFile();
  assert.deepEqual(postFirst.stages(), ['uploadRegistered','uploaded']);
  emit(0, 0, 136, {fileId: fileId - 1n});
  emit(1, 0, 136, {fileId});
  emit(0, 0, 136, {fileId, error:{text:'PRIVATE_INVALID_ERROR'}});
  otherSocket.emit(t.frame(0, 0, 136, {fileId}));
  await tickFile();
  assert.equal(sentOf(64).length, postFirst.sends);
  emit(0, 0, 136, {fileId});
  await acceptFile(postFirst);
  otherSocket.close();

  let finishPost;
  sandbox.fetch = () => new Promise(resolve => { finishPost = resolve; });
  const pushFirst = startFile();
  await tickFile();
  emit(0, 0, 136, {fileId});
  await tickFile();
  assert.equal(sentOf(64).length, pushFirst.sends, 'early push cannot bypass POST validation');
  finishPost(fileResponse(201, {'X-Last-Known-Byte':'3'}));
  await acceptFile(pushFirst);

  for (const [response, stage] of [
    [fileResponse(200, {Range:'0-1/4'}), 'filePostIncomplete'],
    [fileResponse(201), 'filePostIncomplete'],
    [fileResponse(416, {'X-Last-Known-Byte':'1'}), 'filePostIncomplete'],
    [fileResponse(200, {}, '{"error_code":"PRIVATE_POST_ERROR","error_data":"PRIVATE_POST_DATA"}'), 'filePostRejected'],
    [fileResponse(403), null]
  ]) {
    let finishRejectedPost;
    sandbox.fetch = () => new Promise(resolve => { finishRejectedPost = resolve; });
    const attempt = startFile();
    const rejected = assert.rejects(attempt.done, /file upload failed/);
    await tickFile();
    emit(0, 0, 136, {fileId});
    finishRejectedPost(response);
    await rejected;
    assert.equal(sentOf(64).length, attempt.sends);
    assert.deepEqual(attempt.stages(), ['uploadRegistered','uploadFailed', ...(stage ? [stage] : [])]);
  }

  sandbox.fetch = async () => fileResponse(200);
  const failedProcessing = startFile();
  await tickFile();
  emit(0, 0, 136, {fileId, error:'PRIVATE_PROCESSING_ERROR'});
  await assert.rejects(failedProcessing.done, /file upload failed/);
  assert.equal(sentOf(64).length, failedProcessing.sends);
  assert.deepEqual(failedProcessing.stages(), ['uploadRegistered','uploaded','uploadFailed','fileProcessingRejected']);

  // Take control of the dedicated transfer deadline without slowing the suite.
  let expireFile, fileSignal;
  sandbox.setTimeout = (fn, delay) => delay === 60000 ? (expireFile = fn, undefined) : setTimeout(fn, delay);
  sandbox.fetch = async (_url, {signal}) => { fileSignal = signal; return fileResponse(200); };
  const missingProcessing = startFile();
  await tickFile();
  expireFile();
  await assert.rejects(missingProcessing.done, /file upload failed/);
  assert.ok(fileSignal.aborted);
  assert.deepEqual(missingProcessing.stages(), ['uploadRegistered','uploaded','uploadFailed','fileProcessingTimeout']);
  sandbox.setTimeout = setTimeout;
  sandbox.fetch = originalFetch;
  emit(0, 0, 136, {fileId});
  assert.equal(sentOf(64).length, missingProcessing.sends, 'late push cannot send after timeout');

  sandbox.fetch = (_url, {signal}) => {
    fileSignal = signal;
    return new Promise(() => {});
  };
  const stoppedFile = startFile();
  await tickFile();
  emit(0, 0, 136, {fileId});
  await tickFile();
  relay.configure('-100', false);
  relay.configure('-100', true);
  emit(0, 0, 136, {fileId});
  await assert.rejects(stoppedFile.done, /file upload failed/);
  assert.ok(fileSignal.aborted, 'stopping during POST after early completion aborts the transfer');
  assert.equal(sentOf(64).length, stoppedFile.sends, 'a stopped FILE must not send in the next run');
  sandbox.fetch = originalFetch;

  // Synthetic fixtures only: native MAX circle (Telegram video_note) path.
  // No live IDs, tokens, URLs or payload text is used or logged.
  const fetchCalls = [];
  const baseFetch = sandbox.fetch;
  sandbox.fetch = async (url, options) => {
    fetchCalls.push({url, options: options || {}});
    return baseFetch(url, options);
  };
  const noteStages = (from, to) => received.slice(from, to)
    .filter(x => x.kind === 'debug' && x.stage === 'media').map(x => x.code);

  const noteStart = received.length;
  const sendingNote = relay.sendMedia('-100','videoNote',Buffer.from('note').toString('base64'),'кружок','video_note.mp4','video/mp4',12);
  const noteURLRequest = sentOf(82).at(-1);
  assert.ok(noteURLRequest,'native circle upload registration was not sent');
  assert.equal(noteURLRequest.payload.count,1);
  assert.equal(noteURLRequest.payload.type,1,'video-message media type');
  assert.equal(noteURLRequest.payload.uploaderType,1,'direct video-message uploader');
  emit(1,noteURLRequest.seq,82,{info:[{url:'https://upload.example/note',videoId:77,token:'NOTE_TOKEN'}]});
  await new Promise(r => setTimeout(r, 0));
  const directPost = fetchCalls.at(-1);
  assert.ok(directPost,'raw circle bytes were not posted');
  assert.equal(directPost.options.method,'POST');
  assert.equal(directPost.options.headers['Content-Type'],'application/octet-stream');
  assert.ok(directPost.options.headers['Content-Disposition'].startsWith('attachment; filename='));
  assert.ok(!Object.prototype.hasOwnProperty.call(directPost.options.headers,'Content-Range'),
    'direct video-message upload must not send Content-Range');
  const noteSend = sentOf(64).at(-1);
  assert.ok(noteSend,'native circle send was not issued');
  const noteAttach = noteSend.payload.message.attaches[0];
  assert.equal(noteAttach._type,'VIDEO');
  assert.equal(noteAttach.videoType,1,'the native circle flag');
  assert.equal(String(noteAttach.videoId),'77');
  assert.equal(noteAttach.token,'NOTE_TOKEN');
  assert.equal(Object.prototype.toString.call(noteAttach.thumbhash),'[object Uint8Array]','thumbhash must be msgpack BIN');
  assert.deepEqual(Array.from(noteAttach.thumbhash),[0],'base64 thumbhash decodes to raw bytes');
  // The official EM serializer always emits duration + wave on a VIDEO attach
  // whose videoType is 1. Our earlier attach omitted both and opcode 64 was
  // rejected after the upload succeeded; align the wire shape exactly.
  assert.equal(Object.prototype.toString.call(noteAttach.wave),'[object Uint8Array]',
    'wave must be a msgpack BIN, matching the official EM serializer');
  assert.equal(noteAttach.duration,12000,
    'Telegram video_note.duration is seconds; MAX wire duration is milliseconds');
  emit(1,noteSend.seq,64,{message:{id:10}});
  assert.equal(await sendingNote,true);
  assert.deepEqual(noteStages(noteStart, received.length),
    ['uploadRegistered','uploaded','attachBuilt','sendAccepted'],
    'native circle upload stages');

  // Missing thumbhash on the direct route triggers the official processing
  // fallback; the fallback uses a fresh opcode-82 registration and a resumable
  // POST, and must still send exactly one opcode-64 message.
  const fallbackStart = received.length;
  const sent64BeforeFallback = sentOf(64).length;
  sandbox.fetch = (url, options) => {
    fetchCalls.push({url, options: options || {}});
    return {status:200, text: async () => '{}'};
  };
  const sendingFallback = relay.sendMedia('-100','videoNote',Buffer.from('fb').toString('base64'),'','video_note.mp4','video/mp4',12);
  const fbReg = sentOf(82).at(-1);
  emit(1,fbReg.seq,82,{info:[{url:'https://upload.example/fb',videoId:78,token:'DIRECT_TOKEN'}]});
  await new Promise(r => setTimeout(r, 0));
  const fbReg2 = sentOf(82).at(-1);
  assert.ok(fbReg2 && fbReg2.seq !== fbReg.seq,'processing fallback registration was not sent');
  assert.equal(fbReg2.payload.count,1);
  assert.equal(fbReg2.payload.type,1);
  assert.equal(fbReg2.payload.uploaderType,0,'processing uploader');
  emit(1,fbReg2.seq,82,{info:[{url:'https://upload.example/proc',videoId:79,token:'PROC_TOKEN'}]});
  await new Promise(r => setTimeout(r, 0));
  const fallbackPost = fetchCalls.at(-1);
  assert.equal(fallbackPost.options.headers['Content-Range'],'bytes 0-1/2','processing route is resumable');
  const fbSend = sentOf(64).at(-1);
  assert.ok(fbSend);
  assert.equal(sentOf(64).length, sent64BeforeFallback + 1, 'fallback must not duplicate the send');
  const fbAttach = fbSend.payload.message.attaches[0];
  assert.equal(fbAttach._type,'VIDEO');
  assert.equal(fbAttach.videoType,1);
  assert.equal(String(fbAttach.videoId),'79','fallback attach must use the processing videoId/token');
  assert.equal(fbAttach.token,'PROC_TOKEN');
  assert.ok(!Object.prototype.hasOwnProperty.call(fbAttach,'thumbhash'),'processing path leaves thumbhash to the server');
  assert.equal(fbAttach.duration,12000,'fallback attach must carry duration in milliseconds too');
  assert.equal(Object.prototype.toString.call(fbAttach.wave),'[object Uint8Array]',
    'fallback attach must carry wave too');
  const fbStages = noteStages(fallbackStart, received.length);
  assert.ok(fbStages.includes('uploadFailed') && fbStages.includes('processingFallback'));
  emit(1,fbSend.seq,64,{message:{id:11}});
  assert.equal(await sendingFallback,true);

  // A failed circle upload must fail visibly: no silent downgrade to a plain
  // VIDEO and no second opcode-64 message.
  const failNoteStart = received.length;
  const sent64BeforeFail = sentOf(64).length;
  sandbox.fetch = async () => ({status:500, text: async () => ''});
  const failingNote = relay.sendMedia('-100','videoNote',Buffer.from('bad').toString('base64'),'','video_note.mp4');
  const fReg = sentOf(82).at(-1);
  emit(1,fReg.seq,82,{info:[{url:'https://upload.example/fail',videoId:80,token:'FAIL'}]});
  await new Promise(r => setTimeout(r, 0));
  const fReg2 = sentOf(82).at(-1);
  assert.ok(fReg2 && fReg2.seq !== fReg.seq,'failed direct upload must try the processing uploader');
  emit(1,fReg2.seq,82,{info:[{url:'https://upload.example/fail2',videoId:81,token:'FAIL2'}]});
  await assert.rejects(failingNote, /upload 500/, 'a failed circle upload must surface visibly');
  assert.equal(sentOf(64).length, sent64BeforeFail, 'a failed circle upload must not send or downgrade');
  const failStages = noteStages(failNoteStart, received.length);
  assert.ok(failStages.includes('uploadFailed') && failStages.includes('processingFallback'));
  sandbox.fetch = baseFetch;

  // Synthetic fixtures only: native MAX voice (Telegram voice / Opus-Ogg).
  // No live IDs, tokens, URLs or payload text is used or logged.
  const voiceStart = received.length;
  const sent64BeforeVoice = sentOf(64).length;
  sandbox.fetch = async (url, options) => {
    fetchCalls.push({url, options: options || {}});
    return {status: 200, text: async () => '{}', headers: {get: () => null}};
  };
  const sendingVoice = relay.sendMedia('-100', 'voice', Buffer.from('opus').toString('base64'), 'голос', 'voice.ogg', 'audio/ogg', 7);
  const voiceReg = sentOf(82).at(-1);
  assert.ok(voiceReg, 'native voice upload registration was not sent');
  assert.equal(voiceReg.payload.count, 1);
  assert.equal(voiceReg.payload.type, 2, 'opcode 82 audio media type');
  assert.equal(voiceReg.payload.uploaderType, 1, 'ogg uses the direct uploader');
  emit(1, voiceReg.seq, 82, {info: [{url: 'https://upload.example/voice', videoId: 91, token: 'VOICE_TOKEN'}]});
  await new Promise(r => setTimeout(r, 0));
  const voicePost = fetchCalls.at(-1);
  assert.ok(voicePost, 'raw Opus/Ogg bytes were not posted');
  assert.equal(voicePost.options.method, 'POST');
  assert.equal(voicePost.options.headers['Content-Type'], 'application/octet-stream');
  assert.ok(voicePost.options.headers['Content-Disposition'].startsWith('attachment; filename='));
  assert.ok(voicePost.options.headers['Content-Disposition'].includes('voice.ogg'));
  // Official .ogg voice direct upload uses the plain `raw` uploader: Kce() ->
  // qce() sets Content-Type (octet-stream), Content-Disposition and
  // Content-Range. Only the circle's `video-message-direct` protocol omits it.
  assert.equal(voicePost.options.headers['Content-Range'], 'bytes 0-3/4',
    'direct voice upload must send Content-Range like the official raw uploader');
  assert.equal(voicePost.options.body.length, 4, 'synthetic Opus bytes must be posted unchanged');
  const voiceSend = sentOf(64).at(-1);
  assert.ok(voiceSend, 'native voice send was not issued');
  assert.equal(sentOf(64).length, sent64BeforeVoice + 1, 'a voice must produce exactly one send');
  const voiceAttach = voiceSend.payload.message.attaches[0];
  assert.equal(voiceAttach._type, 'AUDIO', 'native voice is an AUDIO attach, not a FILE');
  assert.equal(String(voiceAttach.audioId), '91', 'AUDIO.audioId comes from info[0].videoId');
  assert.equal(voiceAttach.token, 'VOICE_TOKEN');
  assert.equal(voiceAttach.duration, 7000, 'Telegram voice.duration is seconds; MAX wire duration is milliseconds');
  assert.equal(Object.prototype.toString.call(voiceAttach.wave), '[object Uint8Array]', 'wave must be msgpack BIN');
  assert.equal(voiceAttach.wave.length, 0, 'wave must be empty: no fabricated waveform');
  assert.ok(!Object.prototype.hasOwnProperty.call(voiceAttach, 'fileId'), 'no FILE fields on a native voice attach');
  emit(1, voiceSend.seq, 64, {message: {id: 12}});
  assert.equal(await sendingVoice, true);
  assert.deepEqual(noteStages(voiceStart, received.length),
    ['uploadRegistered', 'uploaded', 'attachBuilt', 'sendAccepted'],
    'native voice upload stages');

  // A failed voice upload must fail visibly: no silent downgrade to FILE and no second opcode-64.
  const failVoiceStart = received.length;
  const sent64BeforeVoiceFail = sentOf(64).length;
  sandbox.fetch = async () => ({status: 500, text: async () => ''});
  const failingVoice = relay.sendMedia('-100', 'voice', Buffer.from('bad').toString('base64'), '', 'voice.ogg', 'audio/ogg');
  const vReg = sentOf(82).at(-1);
  emit(1, vReg.seq, 82, {info: [{url: 'https://upload.example/vfail', videoId: 92, token: 'VFAIL'}]});
  await assert.rejects(failingVoice, /upload 500/, 'a failed voice upload must surface visibly');
  assert.equal(sentOf(64).length, sent64BeforeVoiceFail, 'a failed voice upload must not send or downgrade');
  const voiceFailStages = noteStages(failVoiceStart, received.length);
  assert.ok(voiceFailStages.includes('uploadFailed'));
  assert.ok(!voiceFailStages.includes('attachBuilt'));
  sandbox.fetch = baseFetch;

  const runVoiceUpload = response => {
    sandbox.fetch = async () => response;
    const sending = relay.sendMedia('-100', 'voice', Buffer.from('opus').toString('base64'), '', 'voice.ogg', 'audio/ogg', 3);
    const registration = sentOf(82).at(-1);
    emit(1, registration.seq, 82, {info: [{url:'https://upload.example/voice',videoId:93,token:'VOICE_UPLOAD_FIXTURE'}]});
    return sending;
  };
  const voiceResponse = (status, body, headers = {}) => ({
    status, text: async () => body, headers: {get: name => headers[name.toLowerCase()] ?? null}
  });
  for (const [response, stage] of [
    [voiceResponse(200, '{"error_code":"PRIVATE_UPLOAD_CODE","error_data":"PRIVATE_UPLOAD_DATA"}'), 'voiceUploadRejected'],
    [voiceResponse(200, '{}', {'x-last-known-byte': '1'}), 'voiceUploadIncomplete'],
    [voiceResponse(201, '{}', {'range': '0-1/4'}), 'voiceUploadIncomplete'],
    [voiceResponse(201, '{}'), 'voiceUploadIncomplete'],
    [voiceResponse(416, '', {'x-last-known-byte': '2'}), 'voiceUploadIncomplete']
  ]) {
    const start = received.length;
    const before = sentOf(64).length;
    const result = assert.rejects(runVoiceUpload(response), /voice upload/);
    await new Promise(r => setTimeout(r, 0));
    assert.equal(sentOf(64).length, before, 'an unconfirmed voice upload must never reach opcode 64');
    await result;
    assert.deepEqual(noteStages(start, received.length), ['uploadRegistered', 'uploadFailed', stage]);
  }

  for (const [cmd, response, stage] of [
    [3, {error:'error.user.restricted.send', message:'PRIVATE_MESSAGE'}, 'voiceSend.error.user.restricted.send'],
    [3, {error:'private.person.name', localizedMessage:'PRIVATE_LOCALIZED'}, 'voiceSendUnknownError'],
    [3, {error:'error.user.restricted.send\n'}, 'voiceSendUnknownError'],
    [3, {error_code:12345}, 'voiceSendUnknownError'],
    [3, {message:'error.user.restricted.send'}, 'voiceSendUnknownError'],
    [1, {error:'error.user.restricted.send'}, 'voiceSendAckWithError']
  ]) {
    const start = received.length;
    const result = assert.rejects(
      runVoiceUpload(voiceResponse(201, '', {'range': '0-invalid, 0-3/4'})), /rejected/
    );
    await new Promise(r => setTimeout(r, 0));
    emit(cmd, sentOf(64).at(-1).seq, 64, response);
    await result;
    const stages = noteStages(start, received.length);
    assert.ok(stages.includes('uploaded') && stages.includes(stage), stage);
    assert.equal(stages.filter(code => code.startsWith('voiceSend')).length, 1);
  }
  for (const secret of ['PRIVATE_UPLOAD_CODE', 'PRIVATE_UPLOAD_DATA', 'PRIVATE_MESSAGE',
                        'private.person.name', 'PRIVATE_LOCALIZED', 'VOICE_UPLOAD_FIXTURE']) {
    assert.ok(!JSON.stringify(received).includes(secret), 'voice diagnostics must not export server content');
  }
  sandbox.fetch = baseFetch;

  // Opcode-64 rejection diagnostics. Only fixed allowlisted categories cross
  // the postMessage boundary; no error text, code value, ID or URL is posted.
  const rejectedWithCodeStart = received.length;
  const codeReject = relay.sendMedia('-100','video',Buffer.from('r1').toString('base64'),'','clip.mp4');
  const codeReg = sentOf(82).at(-1);
  emit(1,codeReg.seq,82,{info:[{url:'https://upload.example/r1',videoId:82,token:'R1'}]});
  await new Promise(r => setTimeout(r, 0));
  emit(0,0,136,{videoId:82});
  await new Promise(setImmediate);
  emit(3,sentOf(64).at(-1).seq,64,{error_code:12345});
  await assert.rejects(codeReject,/rejected/);
  assert.ok(noteStages(rejectedWithCodeStart, received.length).includes('sendRejectedWithCode'),
    'a numeric error code must map to a fixed allowlisted category');
  assert.ok(!JSON.stringify(received).includes('12345'),'the error code value must never be persisted');

  const rejectedWithStringStart = received.length;
  const stringReject = relay.sendMedia('-100','video',Buffer.from('r2').toString('base64'),'','clip.mp4');
  const stringReg = sentOf(82).at(-1);
  emit(1,stringReg.seq,82,{info:[{url:'https://upload.example/r2',videoId:83,token:'R2'}]});
  await new Promise(r => setTimeout(r, 0));
  emit(0,0,136,{videoId:83});
  await new Promise(setImmediate);
  emit(1,sentOf(64).at(-1).seq,64,{error:'SENSITIVE_SERVER_TEXT'});
  await assert.rejects(stringReject,/rejected/);
  assert.ok(noteStages(rejectedWithStringStart, received.length).includes('sendRejectedWithError'),
    'a string error must map to a fixed allowlisted category');
  assert.ok(!JSON.stringify(received).includes('SENSITIVE_SERVER_TEXT'),'error text must never be persisted');

  const rejectedNoDetailStart = received.length;
  const noDetailReject = relay.sendMedia('-100','video',Buffer.from('r3').toString('base64'),'','clip.mp4');
  const noDetailReg = sentOf(82).at(-1);
  emit(1,noDetailReg.seq,82,{info:[{url:'https://upload.example/r3',videoId:84,token:'R3'}]});
  await new Promise(r => setTimeout(r, 0));
  emit(0,0,136,{videoId:84});
  await new Promise(setImmediate);
  emit(3,sentOf(64).at(-1).seq,64,{});
  await assert.rejects(noDetailReject,/rejected/);
  assert.ok(noteStages(rejectedNoDetailStart, received.length).includes('sendRejectedNoDetail'),
    'a bare cmd=3 rejection must map to a fixed allowlisted category');

  await assert.rejects(relay.send('123','nope'));

  assert.ok(!JSON.stringify(received).includes('SECRET'));
  assert.ok(!JSON.stringify(received).includes('DO NOT EXPORT'));
  assert.ok(!JSON.stringify(received).includes('PRIVATE'));
  ws.close(); assert.equal(relay.enabled,false);
  assert.equal(relayReceived().at(-1).kind,'disconnected');
  console.log('MAX boundary tests passed: binary v10 frame, signed 16-bit seq, msgpack codec, disabled, private chat, old/edited/echo message, real names, photo/video receive and upload, group metadata, restored login, send, disconnect.');
})().catch(error => { console.error(error); process.exit(1); });
