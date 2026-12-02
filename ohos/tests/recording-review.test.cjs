const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require('typescript');

function setup(reviewVideo = true, permissions = {microphone:0}) {
  const source = fs.readFileSync('ohos/src/main/ets/components/MediaCapture.ets', 'utf8')
    .split('  build()')[0].replace(/^import .*;\n/gm, '').replace('@Component', '')
    .replace('export struct', 'export class').replace(/@State /g, '') + '}';
  const code = ts.transpileModule(source, {compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  }}).outputText;
  const calls = [];
  const exports = {};
  vm.runInNewContext(code, {exports, getContext: () => ({applicationInfo:{accessTokenId:1}}), XComponentController: class {},
    abilityAccessCtrl: {createAtManager: () => ({
      checkAccessTokenSync: () => permissions.microphone,
      requestPermissionsFromUser: async (_,names) => {calls.push(...names);return {authResults:[permissions.microphone]};}
    })},
    CaptureRoute: {active: {reviewVideo, videoPath: 'take.mp4', mode:'photoAndVideo'}}, setTimeout, setInterval, clearTimeout, clearInterval,
    fs: {unlink: async path => calls.push('unlink ' + path)}});
  const page = new exports.MediaCapture();
  page.getUIContext = () => ({getRouter: () => ({back: () => calls.push('pop')})});
  page.camera = {stop: async () => calls.push('stop'), release: async () => calls.push('release'),
    configure: async still => calls.push(still ? 'photo session' : 'configure'), start:async()=>calls.push('start'),
    snapshot:async()=>calls.push('snapshot'), canFlip: () => true, canLight: () => false, zoomStops: () => []};
  page.phase = 'recording';
  return {page, calls};
}

test('denying the mixed-mode microphone leaves the shutter in photo mode', async () => {
  const {page,calls} = setup(true, {microphone:-1});
  page.initialize();
  await page.work;
  assert.deepEqual(calls, ['photo session']);
  page.record();
  await page.work;
  assert.equal(page.phase,'ready');
  assert.match(page.recordHint,/拍照/);
  page.takePhoto();
  await page.work;
  assert.equal(page.result,'photo');
  assert.deepEqual(calls,['photo session','ohos.permission.MICROPHONE','snapshot','pop']);
});

test('grant prepares sound recording and requires a new gesture after the permission dialog', async () => {
  const permission = {microphone:-1};
  const {page, calls} = setup(true, permission);
  page.initialize();
  await page.work;
  permission.microphone=0;
  page.record();
  await page.work;
  assert.equal(page.phase,'ready');
  assert.deepEqual(calls,['photo session','ohos.permission.MICROPHONE','release','configure']);
  page.record();
  await page.work;
  assert.equal(page.phase,'recording');
  page.clearTimers();
});

test('review returns to the same camera, then only the confirmed take closes the route', async () => {
  const {page, calls} = setup();
  page.stop();
  await page.work;
  assert.equal(page.phase, 'review');
  assert.deepEqual(calls, ['stop', 'release']);
  assert.equal(page.back(), true);
  await page.work;
  assert.equal(page.phase, 'ready');
  assert.deepEqual(calls, ['stop', 'release', 'unlink take.mp4', 'configure']);
  page.phase = 'recording';
  page.stop();
  await page.work;
  page.close('video');
  assert.equal(page.result, 'video');
  assert.equal(calls.filter(x => x === 'pop').length, 1);
});

test('back while the recorder flushes queues one retake; review survives background', async () => {
  const {page, calls} = setup();
  page.stop();
  assert.equal(page.back(), true);
  await page.work;
  await page.work;
  assert.equal(page.phase, 'ready');
  assert.equal(calls.filter(x => x.startsWith('unlink')).length, 1);
  page.phase = 'review';
  page.backgroundChanged();
  assert.equal(page.foreground, false);
  assert.equal(page.dismissed, false);
  page.foregroundChanged();
  assert.equal(page.foreground, true);
});

test('raw capture closes immediately and never opens the review', async () => {
  const {page, calls} = setup(false);
  page.stop();
  await page.work;
  assert.deepEqual(calls, ['stop', 'pop']);
  assert.equal(page.result, 'video');
});
