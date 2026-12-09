// Opt-in two-route prototype: boundary fixtures for one MAX session listening
// to two validated chats. Uses the shipped relay logic exactly as WebKit does.
const fs = require('fs');
const vm = require('vm');
const assert = require('node:assert/strict');
const source = fs.readFileSync(__dirname + '/../Sources/MessagingBridge/MaxWeb.swift', 'utf8')
  .split('static let script = #"""')[1].split('"""#')[0];

const uploads = [];
const fetchCalls = [];
class WS {
  constructor() { this.readyState = 1; this.handlers = {}; this.sent = []; WS.last = this; }
  addEventListener(type, f) { (this.handlers[type] ||= []).push(f); }
  emit(frame) { for (const f of this.handlers.message || []) f({data: frame}); }
  close() { this.readyState = 3; for (const f of this.handlers.close || []) f(); }
  send(raw) { this.sent.push(raw); }
}
class FakeBlob {
  constructor(parts, options) { this.parts = parts; this.type = options && options.type; }
}
class FakeFormData {
  constructor() { this.items = []; }
  append(key, value) { this.items.push([key, value]); uploads.push({key, value}); }
}
const received = [];
const headers = () => ({get: () => null});
const sandbox = {
  location: {hostname: 'web.max.ru'}, URL, AbortController, TextDecoder, TextEncoder,
  atob: s => Buffer.from(s, 'base64').toString('binary'),
  Blob: FakeBlob, FormData: FakeFormData,
  fetch: async (url, options) => {
    fetchCalls.push({url, options});
    const h = headers();
    if (String(url).includes('photo')) {
      return {status: 200, headers: h, text: async () => '{"photos":{"1":{"token":"PHOTO_TOKEN"}}}'};
    }
    // A non-empty thumbhash makes the video-note direct uploader succeed; the
    // stable file path only needs a complete, non-erroring POST.
    if (options && options.headers) {
      return {status: 200, headers: h, text: async () => '{"thumbhash":"AA=="}'};
    }
    return {status: 200, headers: h, text: async () => '{}'};
  },
  window: {WebSocket: WS, webkit: {messageHandlers: {relay: {postMessage: x => received.push(x)}}}},
  setTimeout, clearTimeout
};
vm.runInNewContext(source, sandbox);
const socket = new sandbox.window.WebSocket('wss://api.oneme.ru/websocket');
const relay = sandbox.window.familyRelay;
const t = relay.__test;
const emit = (cmd, seq, opcode, payload) => socket.emit(t.frame(cmd, seq, opcode, payload));
const parse = raw => t.parse(raw);
const sentOf = opcode => socket.sent.map(parse).filter(f => f && f.cmd === 0 && f.opcode === opcode);
const messages = () => received.filter(x => x.kind === 'message');
const stageCodes = () => received.filter(x => x.kind === 'debug' && x.stage === 'media').map(x => x.code);
const tick = () => new Promise(setImmediate);

(async () => {
  // Both IDs are accepted only through the explicit multi-chat configuration.
  assert.equal(relay.configureChats(['-2001', '-2002', '-2003'], true), false);
  assert.equal(relay.configureChats(['-2001', 'not-an-id'], true), false);
  assert.equal(relay.configureChats(['-2001', '-2002'], true), true);
  assert.deepEqual([relay.chat, relay.chats], ['-2001', ['-2001', '-2002']]);
  relay.loggedIn = true;

  // Push from both configured chats reaches the host; outside chat is ignored.
  const frame = (chat, id, text) => ({chatId: chat, message: {id, sender: {name: 'Анна'}, text, time: Date.now()}});
  emit(0, 0, 128, frame('-2001', 1, 'из A'));
  emit(0, 0, 128, frame('-2002', 2, 'из B'));
  emit(0, 0, 128, frame('-2999', 3, 'вне пар'));
  await tick();
  assert.deepEqual(messages().map(m => [m.chat, m.text]), [['-2001', 'из A'], ['-2002', 'из B']]);

  // Sends are validated against the two configured IDs, without navigation.
  const a = relay.send('-2001', 'в A');
  const fa = sentOf(64).at(-1);
  assert.equal(fa.payload.chatId, -2001);
  emit(1, fa.seq, 64, {});
  assert.equal(await a, true);
  const b = relay.send('-2002', 'в B');
  const fb = sentOf(64).at(-1);
  assert.equal(fb.payload.chatId, -2002);
  emit(1, fb.seq, 64, {});
  assert.equal(await b, true);
  await assert.rejects(relay.send('-2999', 'вне пар'), /offline/);

  // ---- Media: exact stable paths, driven for BOTH configured chats ----

  // Telegram photo → MAX: opcode-80 upload, then opcode-64 PHOTO attach.
  const photoA = Buffer.from('PHOTO_A').toString('base64');
  const photoB = Buffer.from('PHOTO_B').toString('base64');
  const sendPhoto = async (chat, base64, name, caption) => {
    const before = stageCodes().length;
    const done = relay.sendMedia(chat, 'photo', base64, caption, name);
    const reg = sentOf(80).at(-1);
    emit(1, reg.seq, 80, {url: 'https://upload.example/' + name});
    await tick();
    const send = sentOf(64).at(-1);
    assert.equal(send.payload.message.attaches[0]._type, 'PHOTO');
    assert.equal(send.payload.message.attaches[0].photoToken, 'PHOTO_TOKEN');
    assert.equal(send.payload.message.text, caption);
    emit(1, send.seq, 64, {});
    assert.equal(await done, true);
    assert.deepEqual(stageCodes().slice(before),
      ['uploadRegistered', 'uploaded', 'attachBuilt', 'sendAccepted']);
    return send;
  };
  // Raw animated GIF bytes use the image uploader without canvas/first-frame conversion.
  const gif = process.env.BRIDGE_GIF_PRIVATE_SAMPLE ? fs.readFileSync(process.env.BRIDGE_GIF_PRIVATE_SAMPLE)
    : Buffer.from('R0lGODlhAQABAIAAAAAAAP///yH5BAAKAAAALAAAAAABAAEAAAIBRAAh+QQACgAAACwAAAAAAQABAAACAkwAOw==','base64');
  const pendingGIF = relay.sendMedia('-2001', 'photo', gif.toString('base64'), '', 'sticker.gif', 'image/gif');
  const gifRegister = sentOf(80).at(-1);
  emit(1, gifRegister.seq, 80, {url:'https://upload.example/photo-gif'});
  await tick();
  const gifSend = sentOf(64).at(-1);
  assert.equal(gifSend.payload.message.attaches[0]._type, 'PHOTO');
  assert.equal(uploads.at(-1).value.type, 'image/gif');
  assert.deepEqual(Buffer.from(uploads.at(-1).value.parts[0]), gif);
  emit(1, gifSend.seq, 64, {}); await pendingGIF;
  uploads.length = 0;
  const photoSendA = await sendPhoto('-2001', photoA, 'photo-a.jpg', 'фото A');
  const photoSendB = await sendPhoto('-2002', photoB, 'photo-b.jpg', 'фото B');
  assert.equal(photoSendA.payload.chatId, -2001);
  assert.equal(photoSendB.payload.chatId, -2002);
  // Copies are byte-exact: each upload carried only that chat's bytes.
  const formBytes = uploads.filter(u => u.key === 'file').map(u => Buffer.from(u.value.parts[0]).toString());
  assert.deepEqual(formBytes, ['PHOTO_A', 'PHOTO_B']);

  // Telegram video → MAX: opcode-82 registration, VIDEO attach.
  const videoDone = relay.sendMedia('-2001', 'video', Buffer.from('VIDEO_A').toString('base64'), 'видео A', 'a.mp4', 'video/mp4');
  const videoReg = sentOf(82).at(-1);
  emit(1, videoReg.seq, 82, {info: [{url: 'https://upload.example/video-a', videoId: 41, token: 'VIDEO_A'}]});
  await tick();
  assert.equal(sentOf(64).at(-1).payload.message.attaches[0]._type, 'PHOTO', 'VIDEO must wait for processing');
  emit(0, 0, 136, {videoId: 999});
  emit(0, 0, 136, {fileId: 41});
  await tick();
  assert.equal(sentOf(64).at(-1).payload.message.attaches[0]._type, 'PHOTO');
  emit(0, 0, 136, {videoId: 41});
  await tick();
  const videoSend = sentOf(64).at(-1);
  assert.equal(videoSend.payload.chatId, -2001);
  assert.equal(videoSend.payload.message.attaches[0]._type, 'VIDEO');
  emit(1, videoSend.seq, 64, {});
  assert.equal(await videoDone, true);

  // Processing rejection/POST failure never sends opcode 64 or retries.
  const normalFetch = sandbox.fetch;
  for (const [mode, response] of [
    ['processing', {status: 200, headers: headers(), text: async () => '{}'}],
    ['partial', {status: 201, headers: headers(), text: async () => '{}'}],
    ['rejected', {status: 200, headers: headers(), text: async () => '{"error_code":42}'}]
  ]) {
    sandbox.fetch = async () => response;
    const count = sentOf(64).length;
    const done = relay.sendMedia('-2001', 'video', 'Vg==', '', 'v.mp4', 'video/mp4');
    const rejected = assert.rejects(done, /video upload failed/);
    const reg = sentOf(82).at(-1);
    emit(1, reg.seq, 82, {info: [{url: 'https://upload.example/v', videoId: 9007199254740993n, token: 'PRIVATE_TOKEN'}]});
    await tick();
    // Processing notification retains the exact wide ID.
    if (mode === 'processing') emit(0, 0, 136, {videoId: 9007199254740993n, error: 'PRIVATE_PROCESSING_ERROR'});
    await rejected;
    assert.equal(sentOf(64).length, count);
    assert.deepEqual(sentOf(82).at(-1), reg, 'no registration retry');
  }
  // A processing push can beat the HTTP response; both must complete.
  let releasePost;
  sandbox.fetch = () => new Promise(resolve => { releasePost = resolve; });
  const earlyCount = sentOf(64).length;
  const early = relay.sendMedia('-2001', 'video', 'Vg==', '', 'v.mp4', 'video/mp4');
  const earlyReg = sentOf(82).at(-1);
  const exactId = 9007199254740993n;
  emit(1, earlyReg.seq, 82, {info: [{url: 'https://upload.example/early', videoId: exactId, token: 'EXACT_TOKEN'}]});
  await tick();
  emit(0, 0, 136, {videoId: exactId});
  await tick();
  assert.equal(sentOf(64).length, earlyCount, 'processing alone cannot finish POST');
  releasePost({status: 200, headers: headers(), text: async () => '{}'});
  await tick();
  const earlySend = sentOf(64).at(-1);
  assert.deepEqual({...earlySend.payload.message.attaches[0]}, {_type: 'VIDEO', videoId: exactId, token: 'EXACT_TOKEN'});
  emit(1, earlySend.seq, 64, {message: {id: 42}});
  assert.equal(await early, true);
  sandbox.fetch = normalFetch;

  // Native video note (circle) on the other chat: opcode 82 type 1 and a
  // videoType:1 VIDEO attach carrying duration and the default empty wave.
  const noteDone = relay.sendMedia('-2002', 'videoNote', Buffer.from('NOTE_B').toString('base64'), 'кружок', 'note.mp4', 'video/mp4', 12);
  const noteReg = sentOf(82).at(-1);
  assert.deepEqual({...noteReg.payload}, {count: 1, type: 1, uploaderType: 1});
  emit(1, noteReg.seq, 82, {info: [{url: 'https://upload.example/note-b', videoId: 52, token: 'NOTE_B'}]});
  await tick();
  const noteSend = sentOf(64).at(-1);
  assert.equal(noteSend.payload.chatId, -2002);
  const circle = noteSend.payload.message.attaches[0];
  assert.equal(circle._type, 'VIDEO');
  assert.equal(circle.videoType, 1);
  assert.equal(Number(circle.duration), 12000, 'MAX stores circle duration in milliseconds');
  assert.equal(circle.wave.length, 0);
  emit(1, noteSend.seq, 64, {});
  assert.equal(await noteDone, true);

  // Telegram voice .ogg → MAX FILE that waits for opcode 136 confirmation.
  const fileId = 9007199254740993n;
  const fileBefore = stageCodes().length;
  const sendsBeforeFile = sentOf(64).length;
  const fileDone = relay.sendMedia('-2001', 'file', Buffer.from('OGG_A').toString('base64'), 'голос', 'voice.ogg', 'audio/ogg');
  const fileReg = sentOf(87).at(-1);
  assert.equal(fileReg.payload.length, Buffer.from('OGG_A').length);
  emit(1, fileReg.seq, 87, {info: [{fileId, url: 'https://upload.example/file-a', token: 'FILE_A'}]});
  await tick();
  assert.equal(sentOf(64).length, sendsBeforeFile, 'no opcode-64 send before file processing is confirmed');
  emit(0, 0, 136, {fileId: fileId - 1n}); // wrong ID must be ignored
  await tick();
  assert.equal(sentOf(64).length, sendsBeforeFile);
  emit(0, 0, 136, {fileId});
  await tick();
  const fileSend = sentOf(64).at(-1);
  assert.equal(fileSend.payload.chatId, -2001);
  assert.deepEqual({...fileSend.payload.message.attaches[0]}, {_type: 'FILE', fileId});
  const oggPost = fetchCalls.find(c => String(c.url).includes('file-a'));
  assert.deepEqual(Buffer.from(oggPost.options.body), Buffer.from('OGG_A'));
  emit(1, fileSend.seq, 64, {});
  assert.equal(await fileDone, true);
  assert.deepEqual(stageCodes().slice(fileBefore),
    ['uploadRegistered', 'uploaded', 'fileProcessingConfirmed', 'attachBuilt', 'sendAccepted']);

  // A rejected send on one chat changes no allowlist state: the other chat
  // still accepts sends, and the outside chat is still rejected.
  await assert.rejects(relay.sendMedia('-2999', 'photo', photoA, 'вне пар', 'out.jpg'), /offline/);
  const stillA = relay.sendMedia('-2001', 'photo', photoA, 'ещё', 'photo-again.jpg');
  const regAgain = sentOf(80).at(-1);
  emit(1, regAgain.seq, 80, {url: 'https://upload.example/photo-again.jpg'});
  await tick();
  const sendAgain = sentOf(64).at(-1);
  emit(1, sendAgain.seq, 64, {});
  assert.equal(await stillA, true);

  // MAX → Telegram seam: receives from both configured chats carry media; an
  // outside chat is ignored; VIDEO and id-only FILE resolve through opcode
  // 83/88 on the same single session.
  const beforeMsgs = messages().length;
  const pushMedia = (chat, id, attaches, text = '') => emit(0, 0, 128, {
    chatId: chat, message: {id, sender: {name: 'Маша'}, text, time: Date.now(), attaches}
  });
  pushMedia('-2001', 21, [{_type: 'PHOTO', baseUrl: 'https://media.example/from-a.jpg'}]);
  pushMedia('-2002', 22, [{_type: 'FILE', url: 'https://media.example/from-b.ogg', name: 'voice.ogg', mimeType: 'audio/ogg'}]);
  pushMedia('-2999', 23, [{_type: 'PHOTO', baseUrl: 'https://media.example/outside.jpg'}]);
  pushMedia('-2001', 24, [{_type: 'VIDEO', videoId: 71, token: 'RECV_VIDEO'}]);
  await tick();
  const videoReq = sentOf(83).at(-1);
  assert.ok(videoReq, 'video receive must request its URL on the same session');
  emit(1, videoReq.seq, 83, {MP4_720: 'https://media.example/from-a.mp4'});
  pushMedia('-2002', 25, [{_type: 'FILE', fileId: 81, name: 'doc.pdf', mimeType: 'application/pdf'}]);
  await tick();
  const fileReq = sentOf(88).at(-1);
  assert.ok(fileReq, 'file-by-id receive must request its URL on the same session');
  emit(1, fileReq.seq, 88, {url: 'https://media.example/from-b.pdf'});
  await tick();
  const newMessages = messages().slice(beforeMsgs);
  assert.deepEqual(newMessages.map(m => m.chat), ['-2001', '-2002', '-2001', '-2002']);
  assert.deepEqual(newMessages.map(m => m.media[0].url), [
    'https://media.example/from-a.jpg',
    'https://media.example/from-b.ogg',
    'https://media.example/from-a.mp4',
    'https://media.example/from-b.pdf'
  ]);
  assert.equal(newMessages[1].media[0].name, 'voice.ogg');
  assert.equal(newMessages[3].media[0].kind, 'file');
  assert.ok(!newMessages.some(m => m.text.includes('outside') || JSON.stringify(m.media).includes('outside')),
    'a chat outside the two saved pairs must never be relayed');

  // Disabling clears the allowlist; a later ordinary configure stays single.
  assert.equal(relay.configureChats([], false), true);
  await assert.rejects(relay.sendMedia('-2001', 'photo', photoA, 'после выключения', 'a.jpg'), /offline/);
  relay.configure('-100', true);
  assert.equal(relay.chats.length, 0);
  await assert.rejects(relay.sendMedia('-2001', 'photo', photoA, 'обычный маршрут', 'a.jpg'), /offline/);
  const single = relay.send('-100', 'обычный');
  const fs64 = sentOf(64).at(-1);
  assert.equal(fs64.payload.chatId, -100);
  emit(1, fs64.seq, 64, {});
  assert.equal(await single, true);
  assert.equal(relay.configureAccount([], 'no-chats'), false);
  assert.equal(relay.configureAccount(['-2001', '-2001'], 'duplicate'), false);
  assert.equal(relay.configureAccount(['-2001'], 'single-account'), true);
  await assert.rejects(relay.sendAccount('-2002', 'outside', 'single-account'), /offline/);
  assert.equal(relay.configureAccount(['-2001', '-2002'], 'two-account'), true);
  // Positive readiness: page not loading, run/socket authenticated, both
  // selected groups known. Nothing is sent or read by this probe.
  assert.equal(relay.accountRoutesReady(['-2001', '-2002'], 'two-account'), true);
  assert.equal(relay.accountRoutesReady(['-2001', '-2002'], 'stale-run'), false);
  assert.equal(relay.accountRoutesReady(['-2001', '-2999'], 'two-account'), false);
  assert.equal(relay.accountRoutesReady([], 'two-account'), false);
  assert.equal(relay.configureAccount(['-2001', '-2002', '-2003'], 'run-account'), true);
  await assert.rejects(relay.sendAccount('-2001', 'stale', 'two-account'), /offline/);
  // A socket can become unusable before WebKit reports `disconnected`.
  // The rejected photo must be diagnosable even before upload registration.
  {
    const before = stageCodes().length;
    const requests = socket.sent.length;
    socket.readyState = 3;
    await assert.rejects(relay.sendAccountMedia('-2002', 'photo', photoB,
      'PRIVATE_TEXT', 'PRIVATE_FILENAME', 'image/jpeg', 0, 'run-account'), /offline/);
    socket.readyState = 1;
    assert.deepEqual(stageCodes().slice(before), ['sendStarted', 'accountMedia.photo', 'offline', 'failed']);
    assert.equal(socket.sent.length, requests, 'offline photo must not upload or send');
  }
  const replies = [];
  const sendAccount = chat => relay.sendAccount(chat, 'synthetic', 'run-account')
    .then(() => replies.push(chat + ' accepted'), () => replies.push(chat + ' rejected'));
  const pendingA = sendAccount('-2001');
  const requestA = sentOf(64).at(-1);
  const pendingB = sendAccount('-2002');
  const requestB = sentOf(64).at(-1);
  await tick();
  assert.deepEqual(replies, []);
  emit(3, requestA.seq, 64, {error: 'synthetic'});
  await pendingA;
  assert.deepEqual(replies, ['-2001 rejected']);
  emit(1, requestB.seq, 64, {message: {id: 301}});
  await pendingB;
  assert.deepEqual(replies, ['-2001 rejected', '-2002 accepted']);
  const pendingC = sendAccount('-2003');
  const requestC = sentOf(64).at(-1);
  assert.equal(requestC.payload.chatId, -2003);
  assert.equal(requestC.payload.message.attaches.length, 0);
  emit(1, requestC.seq, 64, {});
  await pendingC;

  const before = messages().length;
  emit(0, 0, 128, frame('-2002', 301, 'own ID in B'));
  emit(0, 0, 128, frame('-2003', 301, 'same ID in C'));
  emit(0, 0, 128, frame('-2003', 301, 'duplicate in C'));
  emit(0, 0, 128, frame('-2999', 301, 'outside'));
  await tick();
  assert.deepEqual(messages().slice(before).map(m => [m.chat, m.text, m.accountRun]),
    [['-2003', 'same ID in C', 'run-account']]);
  // Account media resolves on the socket for this run, after the push
  // has been placed in the route's FIFO. Media-only sends also carry the marker.
  const inbound = frame('-2001', 401, 'photo caption');
  inbound.message.attaches = [{_type: 'PHOTO', baseUrl: 'https://media.example/account.jpg'}, {_type: 'AUDIO'}];
  emit(0, 0, 128, inbound);
  const event = messages().at(-1);
  assert.equal(event.accountRun, 'run-account');
  assert.equal(event.accountMedia.length, 1);
  assert.equal(event.unsupportedMedia, true);
  const resolved = await relay.resolveAccountMedia('-2001', '401', event.accountMedia[0], 'run-account');
  assert.equal(resolved.url, 'https://media.example/account.jpg');

  // A forwarded account message keeps the outer chat/id for the pair allowlist
  // and dedupe, but resolves media from the origin chat/message in link.message.
  const beforeForward = messages().length;
  const forwardedText = frame('-2001', 421, '');
  forwardedText.message.link = {type: 'FORWARD', chatId: -2002, chatName: 'Канал',
    message: {id: 521, text: 'из канала'}};
  emit(0, 0, 128, forwardedText);
  await tick();
  assert.equal(messages().length, beforeForward + 1, 'forwarded account text must be relayed');
  assert.equal(messages().at(-1).text, 'из канала');
  assert.equal(messages().at(-1).chat, '-2001');
  emit(0, 0, 128, forwardedText);
  await tick();
  assert.equal(messages().length, beforeForward + 1, 'forwarded account message deduped by outer id');

  const forwardedMedia = frame('-2001', 422, '');
  forwardedMedia.message.link = {type: 'FORWARD', chatId: -2002,
    message: {id: 522, text: 'подпись', attaches: [
      {_type: 'FILE', fileId: 82, name: 'doc.pdf', mimeType: 'application/pdf'}
    ]}};
  emit(0, 0, 128, forwardedMedia);
  const forwardedEvent = messages().at(-1);
  assert.equal(forwardedEvent.text, 'подпись');
  assert.equal(forwardedEvent.accountMedia.length, 1);
  const fileRequestsBefore = sentOf(88).length;
  const resolvedForwardPromise = relay.resolveAccountMedia('-2001', '422', forwardedEvent.accountMedia[0], 'run-account');
  await tick();
  assert.equal(sentOf(88).length, fileRequestsBefore + 1, 'forwarded account file must resolve by id');
  const forwardedFileRequest = sentOf(88).at(-1);
  assert.equal(String(forwardedFileRequest.payload.chatId), '-2002', 'account file lookup uses the origin chat');
  assert.equal(String(forwardedFileRequest.payload.messageId), '522', 'account file lookup uses the origin message id');
  emit(1, forwardedFileRequest.seq, 88, {url: 'https://media.example/account-forwarded.pdf'});
  const resolvedForward = await resolvedForwardPromise;
  assert.equal(resolvedForward.url, 'https://media.example/account-forwarded.pdf');

  // The public ANIMOJI fixture establishes an element, not a media URL.
  // Empty native emoji reports a skip. Existing text survives unchanged.
  const beforeNativeEmoji = messages().length;
  const beforeEmojiRequests = sentOf(64).length;
  const nativeOnly = frame('-2001', 411, '');
  nativeOnly.message.elements = [{type: 'ANIMOJI', attributes: {}}];
  emit(0, 0, 128, nativeOnly);
  const withText = frame('-2002', 411, 'Текст 🙂');
  withText.message.elements = [{type: 'ANIMOJI', attributes: {url: 'https://unused.example/private'}}];
  emit(0, 0, 128, withText);
  await tick();
  const nativeEvents = messages().slice(beforeNativeEmoji);
  assert.deepEqual(nativeEvents.map(m => [m.chat, m.text, m.unsupportedNativeEmoji]),
    [['-2001', '', true], ['-2002', 'Текст 🙂', true]]);
  assert.ok(nativeEvents.every(m => m.hasMedia && m.unsupportedMedia && m.accountMedia.length === 0));
  assert.ok(!JSON.stringify(nativeEvents).includes('unused.example'));
  assert.equal(sentOf(64).length, beforeEmojiRequests);

  const nativeSticker = frame('-2001', 412, '');
  nativeSticker.message.attaches = [{_type: 'STICKER', url: 'https://unused.example/sticker'}];
  emit(0, 0, 128, nativeSticker);
  const stickerEvent = messages().at(-1);
  assert.equal(stickerEvent.unsupportedNativeSticker, true);
  assert.equal(stickerEvent.unsupportedMedia, true);
  assert.equal(stickerEvent.accountMedia.length, 0);
  assert.ok(!JSON.stringify(stickerEvent).includes('unused.example'));
  assert.equal(sentOf(64).length, beforeEmojiRequests);

  // Account media diagnostics must identify the branch and only allowlisted
  // protocol errors, including the actual ACK/rejection envelope distinction.
  for (const [index, kind] of ['photo', 'video', 'videoNote', 'file'].entries()) {
    const before = received.length;
    const beforeSends = sentOf(64).length;
    const done = relay.sendAccountMedia('-2001', kind, photoA, 'PRIVATE_TEXT',
      'PRIVATE_FILENAME', 'application/octet-stream', 1, 'run-account');
    const rejected = assert.rejects(done, error => {
      assert.equal(error.accountSendRejected, true);
      return /rejected/.test(error.message);
    });
    const op = kind === 'photo' ? 80 : kind === 'file' ? 87 : 82;
    const registration = sentOf(op).at(-1);
    emit(1, registration.seq, op, op === 80
      ? {url: 'https://upload.example/photo-diagnostic'}
      : {info: [{url: 'https://upload.example/diagnostic', videoId: 701,
          fileId: 702, token: 'PRIVATE_TOKEN'}]});
    await tick();
    if (kind === 'file' || kind === 'video') {
      emit(0, 0, 136, kind === 'file' ? {fileId: 702} : {videoId: 701});
      await tick();
    }
    assert.equal(sentOf(64).length, beforeSends + 1);
    const send = sentOf(64).at(-1);
    const errors = ['error.user.restricted.send',
      'chat.send.msg.no.permission.because.forwardNotAllowed',
      'comments.channel.send.msg.no.permission.because.blocked', 'service.unavailable'];
    emit(3, send.seq, 64, {error: errors[index], message: 'PRIVATE_SERVER_TEXT'});
    await rejected;
    const diagnostics = received.slice(before).filter(x => x.kind === 'debug' && x.stage === 'media');
    assert.ok(diagnostics.some(x => x.code === 'accountMedia.' + kind));
    assert.ok(diagnostics.some(x => x.code === 'mediaSend.' + errors[index]));
    assert.ok(!JSON.stringify(diagnostics).includes('PRIVATE_'));
  }
  for (const cmd of [1, 3]) {
    const before = received.length;
    const done = relay.sendAccountMedia('-2002', 'photo', photoB, '', '', '', 0, 'run-account');
    const rejected = assert.rejects(done, error => {
      assert.equal(error.accountSendRejected, true);
      return /rejected/.test(error.message);
    });
    const reg = sentOf(80).at(-1);
    emit(1, reg.seq, 80, {url: 'https://upload.example/photo-unknown'});
    await tick();
    const send = sentOf(64).at(-1);
    emit(cmd, send.seq, 64, {error: 'PRIVATE_UNRECOGNIZED_ERROR', errorCode: 'PRIVATE_CODE'});
    await rejected;
    const diagnostics = received.slice(before).filter(x => x.kind === 'debug' && x.stage === 'media');
    assert.ok(diagnostics.some(x => x.code === (cmd === 1 ? 'mediaSendAckWithError' : 'mediaSendUnknownError')));
    assert.ok(!JSON.stringify(diagnostics).includes('PRIVATE_'));
  }

  const sendsBeforeMedia = sentOf(64).length;
  const accountFile = relay.sendAccountMedia('-2001', 'file', photoA, '', 'voice.ogg', 'audio/ogg', 0, 'run-account');
  const accountRegister = sentOf(87).at(-1);
  emit(1, accountRegister.seq, 87, {info: [{fileId: 402, url: 'https://upload.example/account-file'}]});
  await tick();
  assert.equal(sentOf(64).length, sendsBeforeMedia);
  emit(0, 0, 136, {fileId: 402});
  await tick();
  const accountSend = sentOf(64).at(-1);
  assert.equal(accountSend.payload.message.attaches[0]._type, 'FILE');
  assert.notEqual(accountSend.payload.message.text, '');
  const echo = frame('-2001', 403, accountSend.payload.message.text);
  echo.message.attaches = accountSend.payload.message.attaches;
  const beforeEcho = messages().length;
  emit(0, 0, 128, echo);
  assert.equal(messages().length, beforeEcho);
  emit(1, accountSend.seq, 64, {message: {id: 403}});
  assert.equal(await accountFile, true);
  if (process.env.BRIDGE_STICKER_SMOKE_DIR) {
    const read = name => fs.readFileSync(require('path').join(process.env.BRIDGE_STICKER_SMOKE_DIR, name));
    const png = read('static.png');
    const before = stageCodes().length;
    const pendingPhoto = relay.sendAccountMedia('-2001', 'photo', png.toString('base64'),
      '', 'sticker.png', 'image/png', 0, 'run-account');
    const registerPhoto = sentOf(80).at(-1);
    emit(1, registerPhoto.seq, 80, {url: 'https://upload.example/sticker-photo'});
    await tick();
    const photo = sentOf(64).at(-1);
    assert.equal(photo.payload.message.attaches[0]._type, 'PHOTO');
    assert.equal(uploads.at(-1).value.type, 'image/png');
    assert.deepEqual(Buffer.from(uploads.at(-1).value.parts[0]), png);
    emit(1, photo.seq, 64, {message: {id: 500}});
    assert.equal(await pendingPhoto, true);
    assert.deepEqual(stageCodes().slice(before), ['sendStarted', 'accountMedia.photo', 'uploadRegistered', 'uploaded', 'attachBuilt', 'sendAccepted']);

    for (const [index, name] of ['animated.gif', 'vector.gif', 'video.gif'].entries()) {
      const expected = read(name);
      const pendingGIF = relay.sendAccountMedia('-2002', 'photo', expected.toString('base64'),
        '', 'sticker.gif', 'image/gif', 0, 'run-account');
      const register = sentOf(80).at(-1);
      emit(1, register.seq, 80, {url: 'https://upload.example/sticker-photo-' + index});
      await tick();
      const send = sentOf(64).at(-1);
      assert.equal(send.payload.chatId, -2002);
      assert.equal(send.payload.message.attaches[0]._type, 'PHOTO');
      assert.equal(uploads.at(-1).value.type, 'image/gif');
      assert.deepEqual(Buffer.from(uploads.at(-1).value.parts[0]), expected);
      emit(1, send.seq, 64, {message: {id: 510 + index}});
      assert.equal(await pendingGIF, true);
    }
    console.log('Converted PNG and three GIFs reached confirmed synthetic MAX PHOTO sends.');
  }
  assert.equal(relay.configureAccount([], null), true);
  await assert.rejects(relay.sendAccount('-2003', 'stopped', 'run-account'), /offline/);
  console.log('Synthetic MAX socket replies:', replies.join(', '));
  socket.close();
  console.log('Two-route boundary tests passed: text and media A/B both directions, voice FILE136, circle, copies equal, failure isolation, outside chat ignored, explicit allowlist, account 1–3 groups and chat-scoped dedupe, stable single route unchanged.');
})().catch(error => { console.error(error); process.exit(1); });

// Cold account login is authenticated before its chat list arrives.
(async () => {
  const events = [];
  const ctx = {
    ...sandbox, bridgeAccountGroupDiscovery: true,
    window: {WebSocket: WS, webkit: {messageHandlers: {relay: {postMessage: x => events.push(x)}}}}
  };
  vm.runInNewContext(source, ctx);
  const relay = ctx.window.familyRelay;
  const wire = relay.__test;
  const ws = new ctx.window.WebSocket('wss://api.oneme.ru/websocket');
  const emit = (cmd, seq, opcode, payload) => ws.emit(wire.frame(cmd, seq, opcode, payload));
  const groups = Array.from({length: 5}, (_, i) => ({
    id: -2001 - i, type: 'CHAT', status: i === 4 ? 'ARCHIVED' : 'ACTIVE'
  }));
  const [saved] = groups;
  emit(1, 1, 23, {chats: []});
  assert.equal(events.at(-1).kind, 'ready');
  let diagnostic;
  const pending = relay.discoverAccountGroups('cold', summary => { diagnostic = summary; });
  assert.equal(relay.discoverAccountGroups('cold'), pending);
  assert.equal(relay.configureAccount(['-2001'], 'too-early'), false);

  const request = wire.parse(ws.sent.at(-1));
  // Reproduce the old bulk path receiving a system chat but no group.
  emit(1, request.seq, 48, {chats: [{id: 0, type: 'DIALOG', status: 'ACTIVE'}]});
  // A native request and a partial page cannot complete the host's discovery.
  emit(1, 2, 53, {chats: [saved], marker: 0});
  assert.equal(ws.sent.length, 1, 'ready and manual refresh share one request');
  assert.equal(relay.configureAccount(['-2001'], 'native-only'), false);
  assert.equal(request.opcode, 53);
  assert.equal(request.payload.count, 100);
  emit(1, request.seq, 53, {
    chats: [...groups.slice(0, 3), {id: 42, type: 'DIALOG', status: 'ACTIVE'}],
    marker: request.payload.marker - 1
  });
  await tick();
  const next = wire.parse(ws.sent.at(-1));
  assert.equal(next.opcode, 53);
  assert.notEqual(next.seq, request.seq);
  assert.equal(next.payload.marker, request.payload.marker - 1);
  assert.equal(relay.configureAccount(['-2001'], 'partial'), false);
  emit(1, request.seq, 53, {chats: [], marker: 0}); // late completion for the previous page
  emit(1, next.seq, 53, {
    chats: [saved, ...groups.slice(2), {id: -44, type: 'CHANNEL', status: 'ACTIVE'}],
    marker: 0
  });
  assert.deepEqual(Array.from(await pending, group => group.id), groups.map(group => String(group.id)));
  assert.deepEqual({...diagnostic}, {
    outcome: 'complete', pages: 2, replies: 2, dialog: 1, chat: 7, channel: 1, other: 0, duplicates: 2, groups: 5
  });
  assert.equal(relay.enabled, false, 'list completion cannot start a route');
  assert.equal(relay.configureAccount(['-2001'], 'manual-start'), true);

  const refresh = relay.discoverAccountGroups('manual-refresh', summary => { diagnostic = summary; });
  const firstPage = wire.parse(ws.sent.at(-1));
  emit(1, firstPage.seq, 53, {chats: [saved], marker: firstPage.payload.marker - 1});
  await tick();
  const rejectedPage = wire.parse(ws.sent.at(-1));
  emit(3, rejectedPage.seq, 53, {error: 'UNSAFE_FIXTURE'});
  await assert.rejects(refresh, /rejected/);
  assert.equal(diagnostic.outcome, 'rejected');
  assert.equal(diagnostic.groups, 0);
  assert.equal(JSON.stringify(diagnostic).includes('UNSAFE_FIXTURE'), false);
  assert.equal(relay.configureAccount(['-2001'], 'partial'), false);
  ws.close();
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});

// Account discovery runs in its own authenticated socket generation.
(async () => {
  const events = [];
  const ctx = {
    ...sandbox,
    bridgeAccountGroupDiscovery: true,
    window: {WebSocket: WS, webkit: {messageHandlers: {relay: {postMessage: x => events.push(x)}}}}
  };
  vm.runInNewContext(source, ctx);
  const accountRelay = ctx.window.familyRelay;
  const wire = accountRelay.__test;
  const firstSocket = new ctx.window.WebSocket('wss://api.oneme.ru/websocket');
  firstSocket.emit(wire.frame(1, 1, 23, {}));
  assert.equal(events.filter(x => x.kind === 'ready').length, 1);
  firstSocket.emit(wire.frame(1, 1, 23, {}));
  assert.equal(events.filter(x => x.kind === 'ready').length, 1, 'duplicate auth ACK must not start another discovery');
  assert.equal(firstSocket.sent.length, 0, 'account mode leaves discovery to the host');
  const first = accountRelay.discoverAccountGroups('first');
  assert.equal(accountRelay.discoverAccountGroups('first'), first);
  const request = wire.parse(firstSocket.sent.at(-1));
  assert.equal(request.opcode, 53);
  assert.equal(request.payload.count, 100);
  assert.equal(accountRelay.configureAccount(['-2001'], 'blocked'), false);
  firstSocket.emit(wire.frame(1, request.seq, 53, {marker: 0, chats: [
    {id: -2001, type: 'CHAT', status: 'ACTIVE'},
    {id: -2002, type: 'CHAT', status: 'ARCHIVED'},
    {id: -2003, type: 'CHAT', status: 'REMOVED'},
    {id: -2004, type: 'CHAT', status: 'LEFT'},
    {id: -2005, type: 'CHANNEL', status: 'ACTIVE'}
  ]}));
  assert.deepEqual(Array.from(await first, group => group.id), ['-2001', '-2002']);
  assert.equal(accountRelay.configureAccount(['-2001', '-2002'], 'allowed'), true);
  assert.equal(accountRelay.configureAccount(['-2003'], 'blocked'), false);

  const stopped = accountRelay.discoverAccountGroups('stopped');
  const stoppedRequest = wire.parse(firstSocket.sent.at(-1));
  accountRelay.cancelAccountGroupDiscovery('stopped');
  await assert.rejects(stopped, /offline/);
  firstSocket.emit(wire.frame(1, stoppedRequest.seq, 53, {marker: 0, chats: [
    {id: -2001, type: 'CHAT', status: 'ACTIVE'}
  ]}));
  assert.equal(accountRelay.configureAccount(['-2001'], 'blocked'), false);

  const retired = accountRelay.discoverAccountGroups('retired');
  const oldRequest = wire.parse(firstSocket.sent.at(-1));
  assert.equal(accountRelay.configureAccount(['-2001'], 'blocked'), false);
  const retiredCheck = assert.rejects(retired, /offline/);
  firstSocket.close();
  const nextSocket = new ctx.window.WebSocket('wss://api.oneme.ru/websocket');
  nextSocket.emit(wire.frame(1, 1, 23, {}));
  await retiredCheck;
  const current = accountRelay.discoverAccountGroups('current');
  const newRequest = wire.parse(nextSocket.sent.at(-1));
  firstSocket.emit(wire.frame(1, oldRequest.seq, 53, {marker: 0, chats: [{id: -2001, type: 'CHAT', status: 'ACTIVE'}]}));
  // Even a reply with the current request's seq cannot satisfy a different socket.
  firstSocket.emit(wire.frame(1, newRequest.seq, 53, {marker: 0, chats: [{id: -2001, type: 'CHAT', status: 'ACTIVE'}]}));
  nextSocket.emit(wire.frame(1, newRequest.seq, 53, {marker: 0, chats: []}));
  assert.equal((await current).length, 0);
  assert.equal(accountRelay.configureAccount(['-2001'], 'blocked'), false);
  const incomplete = accountRelay.discoverAccountGroups('incomplete');
  const incompleteRequest = wire.parse(nextSocket.sent.at(-1));
  nextSocket.emit(wire.frame(1, incompleteRequest.seq, 53, {chats: []}));
  await assert.rejects(incomplete, /invalid groups/);

  const stalled = accountRelay.discoverAccountGroups('stalled');
  const stalledRequest = wire.parse(nextSocket.sent.at(-1));
  const sentCount = nextSocket.sent.length;
  nextSocket.emit(wire.frame(1, stalledRequest.seq, 53, {chats: [], marker: stalledRequest.payload.marker}));
  await assert.rejects(stalled, /invalid groups/);
  assert.equal(nextSocket.sent.length, sentCount, 'a stalled cursor must not send another page request');

  const unknown = accountRelay.discoverAccountGroups('unknown');
  const unknownRequest = wire.parse(nextSocket.sent.at(-1));
  nextSocket.emit(wire.frame(1, unknownRequest.seq, 53, {marker: 0, chats: [{id: -2001, type: 'CHAT'}]}));
  await assert.rejects(unknown, /unknown membership/);
  assert.equal(accountRelay.configureAccount(['-2001'], 'blocked'), false);
  nextSocket.close();
  console.log('account MAX discovery: list completion, membership, socket binding and cancellation OK');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
