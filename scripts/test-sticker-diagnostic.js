const fs = require('fs'), vm = require('vm'), assert = require('node:assert/strict');
let source = fs.readFileSync(__dirname + '/../Sources/MessagingBridge/Resources/relay.js', 'utf8');
if (process.env.DIAGNOSTIC_MUTANT) source = source.replace("String(chat.id) !== '-81679480342664'", 'false');
const codec = source.slice(source.indexOf('      function decodeMsgpack'), source.indexOf('      if (typeof bridgeStickerDiagnostic'));
const {makeFrame,parseFrame} = vm.runInNewContext(`const td=new TextDecoder(),te=new TextEncoder(); ${codec}; ({makeFrame,parseFrame})`, {TextDecoder,TextEncoder});
async function run(kind) {
 const events=[], requests=[], timers=[]; let time=0;
 class WS {
  constructor(){this.readyState=1;this.handlers={};this.sent=[]}
  addEventListener(t,f){(this.handlers[t] ||= []).push(f)}
  send(x){this.sent.push(x)}
  emit(x){for(const f of this.handlers.message||[])f({data:x})}
 }
 const window={WebSocket:WS,webkit:{messageHandlers:{relay:{postMessage:x=>{events.push(x);if(x.kind==='sticker-diagnostic-ready')window.resolveAllowlistedSticker()}}}}};
 vm.runInNewContext(`const bridgeStickerDiagnostic=true; ${source}`, {window,location:{hostname:'web.max.ru'},TextDecoder,TextEncoder,URL,AbortController,Uint8Array,ArrayBuffer,performance:{now:()=>time},setTimeout:f=>(timers.push(f),timers.length),clearTimeout:()=>{},btoa:s=>Buffer.from(s,'binary').toString('base64'),fetch:async(url,options)=>{
  requests.push({url,options}); if(kind==='redirect')throw new Error('redacted');
  let sent=false;
  return {ok:true,body:{getReader:()=>({read:async()=>{
   if(kind==='downloadExpired')time=90000;
   return sent?{done:true}:(sent=true,{done:false,value:new Uint8Array(kind==='oversize'?8388609:4)});
  },cancel:async()=>{}})}};
 }});
 assert.equal(window.familyRelay,undefined);
 const ws=new window.WebSocket('wss://api.oneme.ru/websocket');
 const other=new window.WebSocket('wss://api.max.ru/websocket');
 const invalid=new window.WebSocket('wss://evil.invalid/websocket');
 for (const op of [32,49,50,53,64,80,82,87,89,128,999]) ws.send(makeFrame(0,1,op,{}));
 assert.equal(ws.sent.length,0);
 invalid.send(makeFrame(0,2,23,{}));assert.equal(invalid.sent.length,0);
 ws.emit(makeFrame(1,2,23,{}));assert.equal(ws.sent.length,0,'unsolicited auth does not trigger resolver');
 ws.send(makeFrame(0,2,23,{}));
 ws.emit(makeFrame(1,3,23,{}));assert.equal(ws.sent.length,1);
 ws.emit(makeFrame(1,2,23,{}));
 window.resolveAllowlistedSticker();
 const resolver=parseFrame(ws.sent[1]);
 assert.equal(resolver.opcode,89); assert.equal(resolver.cmd,0);
 assert.equal(JSON.stringify(resolver.payload),JSON.stringify({link:'/c/-81679480342664/AaJC7IwnP0w'}));
 other.send(makeFrame(0,3,23,{}));other.emit(makeFrame(1,3,23,{}));
 ws.emit(makeFrame(1,2,23,{}));assert.equal(ws.sent.length,2,'one resolver only');assert.equal(other.sent.length,1);
 const payload={chat:{id:kind==='wrongChat'?'1':'-81679480342664',options:{DISABLE_FORWARD:kind==='chatProtected'}},message:{id:123456,protected:kind==='protected',text:'PRIVATE',attaches:[{_type:'STICKER',url:kind==='host'?'https://evil.invalid/x':'https://api.max.ru/media',stickerToken:'SECRET',stickerId:987654,stickerType:'LIVE',unknown:'PRIVATE'}]}};
 if(kind==='messageChat')payload.message.chatId='foreign';
 if(kind==='malformedProtection')payload.chat.options.DISABLE_FORWARD='false';
 if(kind==='forward')payload.message.link={type:'FORWARD'};
 if(kind==='noSticker')payload.message.attaches=[];
 if(kind==='unknownEnum')payload.message.attaches[0].stickerType='SECRET';
 if(kind==='wrongSocket')other.emit(makeFrame(1,resolver.seq,89,payload));
 else if(kind==='wrongSeq')ws.emit(makeFrame(1,resolver.seq+1,89,payload));
 else if(kind==='wrongOpcode')ws.emit(makeFrame(1,resolver.seq,88,payload));
 else if(kind==='push')ws.emit(makeFrame(0,resolver.seq,89,payload));
 else {
  if(kind==='expired')time=90000;
  if(kind==='closed')for(const f of ws.handlers.close||[])f();
  ws.emit(makeFrame(kind==='reject'?3:1,resolver.seq,89,payload));
 }
 await new Promise(setImmediate);
 const noFetch=['wrongChat','messageChat','protected','chatProtected','malformedProtection','forward','noSticker','host','wrongSocket','wrongSeq','wrongOpcode','push','expired','closed','reject'].includes(kind);
 assert.equal(requests.length,noFetch?0:1,kind);
 const sample=events.filter(e=>e.kind==='sticker-diagnostic');
 assert.equal(sample.length,['valid','unknownEnum'].includes(kind)?1:0,kind);
 const shape=events.find(e=>e.kind==='sticker-diagnostic-shape');
 if(shape){assert.equal(shape.fields.stickerType.enum,kind==='unknownEnum'?undefined:'LIVE');assert.deepEqual(Object.keys(shape.fields).sort(),['stickerId','stickerToken','stickerType','url']);}
 const serialized=JSON.stringify(events);
 for(const secret of ['SECRET','PRIVATE','987654','123456','https://','foreign'])assert.ok(!serialized.includes(secret),kind+' leaks '+secret);
 for(const r of requests){assert.equal(r.options.redirect,'error');assert.equal(r.options.credentials,'omit');assert.equal(r.options.method,'GET');assert.ok(r.options.signal)}
 if (!noFetch) {
  ws.emit(makeFrame(1,resolver.seq,89,payload)); await new Promise(setImmediate);
  assert.equal(requests.length,1,'duplicate response');
 }
 time=90000; timers[0]();ws.emit(makeFrame(1,resolver.seq,89,payload));
 const reconnect=new window.WebSocket('wss://api.max.ru/websocket');
 reconnect.send(makeFrame(0,2,23,{}));assert.equal(reconnect.sent.length,0);
}
(async()=>{for(const kind of ['valid','wrongChat','messageChat','protected','chatProtected','malformedProtection','forward','noSticker','host','wrongSocket','wrongSeq','wrongOpcode','push','expired','closed','reject','oversize','redirect','downloadExpired','unknownEnum'])await run(kind);console.log('sticker resolver boundaries PASS (20 cases)')})().catch(e=>{console.error(e);process.exit(1)});
