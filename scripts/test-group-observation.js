// Offline verification of the opt-in background-group observation script.
// It drives the exact script embedded in MaxGroupObservationScript.swift with
// a fake WebSocket and checks redaction, filtering, counting and zero sends.
const fs = require('fs');
const vm = require('vm');
const assert = require('node:assert/strict');

const swift = fs.readFileSync(__dirname + '/../Sources/MessagingBridge/MaxGroupObservationScript.swift', 'utf8');
const source = swift.split('groupObservationScript = #"""')[1].split('"""#')[0];
assert.ok(source.includes("kind:'group-observation'"), 'expected the isolated observation script');
assert.ok(!source.includes('familyRelay'), 'observation script must not define the relay');

function enc(value) {
  const out = [];
  const byte = n => out.push(n & 255);
  const bytes = arr => { for (const b of arr) out.push(b); };
  const uint = (n, width) => { for (let i = width - 1; i >= 0; i--) byte(n >>> (8 * i)); };
  const str = s => {
    const b = Buffer.from(String(s), 'utf8');
    if (b.length <= 31) byte(0xa0 | b.length);
    else if (b.length <= 255) { byte(0xd9); byte(b.length); }
    else { byte(0xda); byte(b.length >> 8); byte(b.length); }
    bytes(b);
  };
  const num = n => {
    if (!Number.isSafeInteger(n)) throw new Error('unsupported test integer');
    if (n >= 0) {
      if (n <= 0x7f) byte(n);
      else if (n <= 0xff) { byte(0xcc); byte(n); }
      else if (n <= 0xffff) { byte(0xcd); uint(n, 2); }
      else { byte(0xce); uint(n, 4); }
    } else {
      if (n >= -32) byte(n);
      else if (n >= -128) { byte(0xd0); byte(n); }
      else if (n >= -32768) { byte(0xd1); uint(n + 0x10000, 2); }
      else { byte(0xd2); uint(n >>> 0, 4); }
    }
  };
  const map = o => {
    const keys = Object.keys(o).filter(k => o[k] !== undefined);
    if (keys.length <= 15) byte(0x80 | keys.length);
    else { byte(0xde); uint(keys.length, 2); }
    for (const k of keys) { str(k); encode(o[k]); }
  };
  const arr = a => {
    if (a.length <= 15) byte(0x90 | a.length);
    else { byte(0xdc); uint(a.length, 2); }
    for (const v of a) encode(v);
  };
  const encode = v => {
    if (v === null) { byte(0xc0); return; }
    if (v === true) { byte(0xc3); return; }
    if (v === false) { byte(0xc2); return; }
    if (typeof v === 'bigint') { byte(0xcf); for (let i = 7; i >= 0; i--) byte(Number((v >> (8n * BigInt(i))) & 255n)); return; }
    if (typeof v === 'number') { num(v); return; }
    if (typeof v === 'string') { str(v); return; }
    if (Array.isArray(v)) { arr(v); return; }
    if (v instanceof Uint8Array) { byte(0xc4); byte(v.length); bytes(v); return; }
    if (typeof v === 'object') { map(v); return; }
    throw new Error('encode ' + typeof v);
  };
  encode(value);
  return Uint8Array.from(out);
}
function frame(cmd, seq, opcode, payload) {
  const body = payload === undefined ? new Uint8Array(0) : enc(payload);
  const out = new Uint8Array(10 + body.length);
  const h = new DataView(out.buffer);
  out[0] = 10; out[1] = cmd; h.setInt16(2, seq); h.setInt16(4, opcode); out[6] = 0;
  out[7] = (body.length >>> 16) & 255; out[8] = (body.length >>> 8) & 255; out[9] = body.length & 255;
  out.set(body, 10);
  return out;
}

class WS {
  constructor(url) { this.url = url; this.readyState = 1; this.handlers = {}; this.sent = []; }
  addEventListener(type, f) { (this.handlers[type] ||= []).push(f); }
  emit(raw) { for (const f of this.handlers.message || []) f({data: raw}); }
  close() { this.readyState = 3; for (const f of this.handlers.close || []) f(); }
  send(raw) { this.sent.push(raw); }
}
const message = (id, time, extra = {}) => ({id, sender: 999, text: 'PRIVATE_TEXT', time, ...extra});
const push = (chat, msg) => frame(0, 0, 128, {chatId: chat, message: msg});

function make() {
  const events = [];
  let elapsed = 0, timer;
  const window = {WebSocket: WS, webkit: {messageHandlers: {relay: {postMessage: x => events.push(x)}}}};
  vm.runInNewContext(source, {
    location: {hostname: 'web.max.ru'}, URL, TextDecoder, TextEncoder, ArrayBuffer, DataView, Uint8Array,
    Blob, Date: {now: () => 0}, window, performance: {now: () => elapsed},
    setTimeout: (fn, delay) => { assert.equal(delay, 120000); timer = fn; return 1; },
    clearTimeout: () => { timer = undefined; }
  });
  const socket = new window.WebSocket('wss://api.oneme.ru/websocket');
  const other = new window.WebSocket('wss://other.example/websocket');
  return {
    window, socket, other, events,
    codes: () => events.map(e => e.event),
    output: () => JSON.stringify(events),
    advance: ms => { elapsed += ms; },
    fireTimer: () => { assert.ok(timer, 'expected an active timer'); timer(); }
  };
}

async function testRedactionFilteringAndCounters() {
  const o = make();
  const auth = frame(1, 100, 23, {profile: {contact: {id: 888, names: 'PRIVATE_NAME'}}, token: 'PRIVATE_AUTH', chats: [{id: '-111', title: 'PRIVATE_TITLE'}]});
  o.socket.emit(auth);
  assert.deepEqual(o.codes(), ['SOCKET_READY']);
  o.window.armBridgeGroupObservation();
  o.window.armBridgeGroupObservation();
  assert.deepEqual(o.codes(), ['SOCKET_READY', 'READY']);

  // Wrong socket, non-opcode128, replay, edit, duplicate and self-echo are ignored.
  o.other.emit(push('-111', message(1, 0)));
  o.socket.emit(frame(1, 0, 6, {chatId: '-111'}));
  o.socket.emit(push('-111', message(2, -5000)));
  o.socket.emit(push('-111', message(3, 0, {status: 'EDITED'})));
  o.socket.emit(push('-111', message(4, 0, {updateTime: 123})));
  o.socket.emit(push('-111', message(5, 0, {sender: 888})));

  o.socket.emit(push('-111', message(10, 0, {token: 'PRIVATE_TOKEN', url: 'https://PRIVATE_URL'})));
  o.socket.emit(push('-111', message(10, 0)));                       // duplicate
  o.socket.emit(push('-222', message(11, 0)));
  o.socket.emit(frame(0, 0, 128, {chatId: '-222', message: {id: 12, time: 0, status: 'SPAM', attaches: [{_type: 'AUDIO', token: 'PRIVATE_TOKEN'}]}}));
  o.socket.emit(push('-111', message(13, 0)));
  o.socket.emit(push('-222', message(14, 0)));
  assert.deepEqual(o.codes(), ['SOCKET_READY', 'READY', 'NEW', 'NEW', 'NEW', 'NEW']);

  o.fireTimer();
  assert.deepEqual(o.codes(), ['SOCKET_READY', 'READY', 'NEW', 'NEW', 'NEW', 'NEW', 'EXPIRED']);
  const last = JSON.parse(o.output()).at(-1);
  assert.deepEqual(last.counts, {A: 2, B: 2});
  assert.deepEqual(last.order, ['A', 'B', 'A', 'B']);
  assert.equal(last.sufficient, true);
  assert.equal(last.extraGroups, false);
  assert.equal(last.selfEchoSkipped, 1);

  const output = o.output();
  for (const secret of ['-111', '-222', 'PRIVATE_TEXT', 'PRIVATE_TOKEN', 'PRIVATE_URL',
                        'PRIVATE_NAME', 'PRIVATE_TITLE', 'PRIVATE_AUTH', '888', '999',
                        '"id"', '"chatId"', '"sender"', '"text"', '"url"', '"token"']) {
    assert.ok(!output.includes(secret), 'diagnostic payload leaked ' + secret);
  }
  assert.equal(o.window.familyRelay, undefined);
  assert.deepEqual(o.socket.sent, []);
  assert.deepEqual(o.other.sent, []);
  assert.equal(o.socket.send, WS.prototype.send, 'no send wrapper in observation mode');
}

async function testThirdGroupRearmAndExpiryOnActivity() {
  const o = make();
  o.socket.emit(frame(1, 100, 19, {me: {id: 888}}));
  o.window.armBridgeGroupObservation();
  o.socket.emit(push('-333', message(1, 0)));
  o.socket.emit(push('-111', message(2, 0)));
  o.socket.emit(push('-222', message(3, 0)));   // third distinct group: ignored
  o.socket.emit(push('-111', message(4, 0)));
  o.socket.emit(push('-222', message(5, 0)));
  let last = JSON.parse(o.output()).filter(e => e.event === 'EXPIRED').at(-1);
  assert.equal(last, undefined);

  o.advance(120000);
  o.socket.emit(push('-111', message(6, 0)));
  assert.equal(o.codes().at(-1), 'EXPIRED');
  last = JSON.parse(o.output()).at(-1);
  assert.deepEqual(last.counts, {A: 1, B: 2});
  assert.deepEqual(last.order, ['A', 'B', 'B']);
  assert.equal(last.extraGroups, true, 'a third group is recorded only as a boolean');

  o.socket.emit(push('-111', message(7, 0)));   // terminal: no more NEW events
  assert.equal(o.codes().filter(c => c === 'NEW').length, 3);
  o.window.armBridgeGroupObservation();          // explicit rearm, second phase
  o.socket.emit(push('-222', message(8, 0)));
  o.socket.emit(push('-333', message(9, 0)));
  o.fireTimer();
  const finals = JSON.parse(o.output()).filter(e => e.event === 'EXPIRED');
  assert.equal(finals.length, 2);
  assert.deepEqual(finals[1].counts, {A: 1, B: 1}, 'phase two starts with fresh aliases');
  assert.deepEqual(finals[1].order, ['A', 'B']);
  assert.deepEqual(o.socket.sent, []);
}

async function testBlobFramesAndDisconnect() {
  const o = make();
  o.socket.emit(new Blob([frame(1, 100, 23, {})]));
  await new Promise(setImmediate);
  o.window.armBridgeGroupObservation();
  o.socket.emit(new Blob([push('-111', message(20, 0))]));
  await new Promise(setImmediate);
  assert.deepEqual(o.codes(), ['SOCKET_READY', 'READY', 'NEW']);
  o.socket.close();
  assert.equal(o.codes().at(-1), 'DISCONNECTED');
  assert.deepEqual(o.socket.sent, []);
}

(async () => {
  await testRedactionFilteringAndCounters();
  await testThirdGroupRearmAndExpiryOnActivity();
  await testBlobFramesAndDisconnect();
  console.log('group-observation offline tests passed');
})().catch(e => { console.error(e); process.exit(1); });
