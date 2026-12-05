// Offline probe of the pinned public MAX bundle. No browser/session/network.
// curl -fSs https://web.max.ru/_app/immutable/chunks/D0OzoqHp.js -o /tmp/max-official.js
// node scripts/test-max-animation-contract.js /tmp/max-official.js
const fs = require('node:fs');
const vm = require('node:vm');
const crypto = require('node:crypto');
const assert = require('node:assert/strict');
const bytes = fs.readFileSync(process.argv[2]);
assert.equal(crypto.createHash('sha256').update(bytes).digest('hex'),
  '3d300974d8508a3674a5f56e4be618249fb4dea8661044398fbc96f91b32a181', 'public bundle changed; re-audit before updating hash');
const source = bytes.toString('utf8');
function between(start, end) {
  const a = source.indexOf(start), b = source.indexOf(end, a + start.length);
  assert.ok(a >= 0 && b > a, start);
  return source.slice(a, b);
}
const classes = [['PM', 'FM'], ['LM', 'RM'], ['RM', 'zM'], ['HM', 'UM'], ['UM', 'WM']]
  .map(([a,b]) => `const ${between(a + '=class', ',' + b + '=class')};`).join('\n');
const context = {URL};
const models = vm.runInNewContext(`
 const S = f => f, j = f => f(), _C = 'https://example.invalid/preview';
 const NM = {next64: () => 1n}, uM = {resolveId: x => x}, lM = uM;
 const zA = URL;
 ${classes}
 ({PM, LM, RM, HM, UM});`, context, {timeout: 1000});
const gifFile = new models.PM([{_type:'FILE', fileId:1n, name:'sticker.gif',
  preview:{_type:'PHOTO', url:'https://example.invalid/poster.png', mp4Url:'https://example.invalid/animation.mp4'}}]);
assert.equal(gifFile.photosVideos.length, 0);
assert.ok(gifFile.files[0] instanceof models.UM);
assert.ok(gifFile.files[0].preview instanceof models.LM);
assert.equal(gifFile.files[0].preview.mp4Url, undefined, 'FILE PHOTO preview discards animation source');
const photo = new models.PM([{_type:'PHOTO', url:'https://example.invalid/poster.png', mp4Url:'https://example.invalid/animation.mp4'}]);
assert.ok(photo.photosVideos[0] instanceof models.RM);
assert.equal(photo.photosVideos[0].mp4Url.pathname, '/animation.mp4');
const sticker = new models.PM([{_type:'STICKER', stickerId:2n, width:128, height:128,
  url:'https://example.invalid/poster.png', lottieUrl:'https://example.invalid/vector.json', mp4Url:'https://example.invalid/animation.mp4'}]);
assert.ok(sticker.sticker instanceof models.HM);
assert.equal(sticker.sticker.lottieUrl.pathname, '/vector.json');
assert.equal(sticker.sticker.mp4Url.pathname, '/animation.mp4');
// Opt-in RED: reproduces the incorrect expectation that GIF FILE is media animation.
if (process.env.MAX_EXPECT_FILE_ANIMATION === '1') assert.equal(gifFile.photosVideos.length, 1);
const resolveLink = vm.runInNewContext(`const K = f => f; const ${between('GI=K(', ',KI=K(')}; GI`, {}, {timeout:1000});
(async () => {
 // Execute the official image classifier and GIF compression bypass.
 const image = vm.runInNewContext(`${between('function sk(', 'async function Fce(')}; ({sk,Pce})`, {}, {timeout:1000});
 const file = {type:'image/gif', bytes:Buffer.from('GIF89a-original-frames')};
 assert.equal(image.sk({file}), true);
 assert.equal(image.sk({file,asFile:true}), false);
 const result = await image.Pce({file,compression:{imageQuality:0.1}});
 assert.equal(result.file, file, 'GIF compression must preserve the exact original file');
 assert.equal(result.conversion.kind, 'skipped');
 assert.ok(source.includes('return{_type:`PHOTO`,photoToken:e.token??``}'), 'official image send serializer');
 const calls = [];
 const link = '/c/-81679480342664/AaJC7IwnP0w';
 await resolveLink({link}, {send: async (opcode, payload) => {calls.push({opcode,payload}); return {};}});
 assert.equal(calls.length, 1);
 assert.equal(calls[0].opcode, 89);
 assert.equal(calls[0].payload.link, link);
 assert.equal(Object.keys(calls[0].payload).join(','), 'link');
 console.log('MAX public model contract PASS: FILE preview / animated PHOTO / STICKER / exact-link opcode 89');
 console.log('Static model probe only: server conversion and client playback NOT tested.');
})().catch(error => {console.error(error); process.exitCode = 1;});
