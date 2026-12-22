const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require('typescript');

function setup(reviewVideo = true, permissions = {microphone:0}, timers = {}) {
  const source = fs.readFileSync('ohos/src/main/ets/components/MediaCapture.ets', 'utf8')
    .split('  build()')[0].replace(/^import .*;\n/gm, '').replace('@Component', '')
    .replace('export struct', 'export class').replace(/@State /g, '') + '}';
  const code = ts.transpileModule(source, {compilerOptions: {
    target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
  }}).outputText;
  const calls = [];
  const exports = {};
  vm.runInNewContext(code, {exports, ImageFit:{Contain:0}, TouchType:{Down:0, Up:1, Cancel:2}, getContext: () => ({applicationInfo:{accessTokenId:1}}), XComponentController: class {},
    abilityAccessCtrl: {createAtManager: () => ({
      checkAccessTokenSync: () => permissions.microphone,
      requestPermissionsFromUser: async (_,names) => {calls.push(...names);return {authResults:[permissions.microphone]};}
    })},
    CaptureRoute: {active: {reviewVideo, videoPath: 'take.mp4', mode:'photoAndVideo'}}, setTimeout, setInterval, clearTimeout, clearInterval, ...timers,
    fs: {unlink: async path => calls.push('unlink ' + path)}});
  const page = new exports.MediaCapture();
  page.getUIContext = () => ({getRouter: () => ({back: () => calls.push('pop')})});
  page.camera = {stop: async () => calls.push('stop'), release: async () => calls.push('release'), meetsMinimum: async () => true,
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

test('video-only in a new camera session holds to record and releases to stop; legacy remains tap-to-toggle', async () => {
  const {page,calls}=setup();
  page.request.mode='videoOnly';
  page.request.cameraSession=true;
  page.phase='ready';
  page.touch({type:0});
  page.touch({type:1});
  await page.work;
  assert.deepEqual(calls,[]);
  assert.match(page.recordHint,/长按/);
  page.touch({type:0});
  await new Promise(resolve=>setTimeout(resolve,400));
  await page.work;
  assert.deepEqual(calls,['start']);
  page.touch({type:1});
  await page.work;
  assert.equal(page.phase,'review');
  assert.deepEqual(calls,['start','stop','release']);
  const legacy=setup();
  legacy.page.phase='ready';
  legacy.page.request.mode='videoOnly';
  legacy.page.touch({type:0});
  legacy.page.touch({type:1});
  await legacy.page.work;
  assert.deepEqual(legacy.calls,['start']);
  legacy.page.touch({type:0});
  legacy.page.touch({type:1});
  await legacy.page.work;
  assert.deepEqual(legacy.calls,['start','stop','release']);
});

test('a finalized short take is rejected and deleted before the camera reopens', async () => {
  const {page,calls}=setup();
  page.request.minimumMs=1000;
  page.camera.meetsMinimum=async minimum=>{assert.equal(minimum,1000);return false;};
  page.stop();
  await page.work;
  await page.work;
  assert.deepEqual(calls,['stop','release','unlink take.mp4','configure']);
  assert.equal(page.phase,'ready');
  assert.match(page.recordHint,/1秒/);
  assert.equal(page.result,'');
});

test('only the new camera combines the release instruction with elapsed time and limit', () => {
  const {page} = setup();
  page.request.limitMs = 3000;
  assert.equal(page.hintText(), '00:00 / 00:03');
  page.request.cameraSession = true;
  assert.equal(page.hintText(), '松开结束  00:00 / 00:03');
  page.elapsed = 1970;
  assert.equal(page.hintText(), '松开结束  00:01 / 00:03');
  page.request.limitMs = 125000;
  page.elapsed = 60000;
  assert.equal(page.hintText(), '松开结束  01:00 / 02:05');
});

test('video tap and short take replace the hint only until expiry, a new gesture or close', async t => {
  t.mock.timers.enable({apis:['setTimeout']});
  const {page} = setup(true, {microphone:0}, {setTimeout, clearTimeout});
  page.request.cameraSession = true;
  page.request.mode = 'videoOnly';
  page.phase = 'ready';
  const tap = () => {page.touch({type:0});page.touch({type:1});};
  tap();
  assert.equal(page.hintText(), '长按录像，松开结束');
  t.mock.timers.tick(2400);
  tap();
  t.mock.timers.tick(100);
  assert.equal(page.hintText(), '长按录像，松开结束');
  t.mock.timers.tick(2400);
  assert.equal(page.hintText(), '长按录像');
  tap();
  page.touch({type:0});
  assert.equal(page.hintText(), '长按录像');
  page.touch({type:2});
  page.camera.meetsMinimum = async ms => {assert.equal(ms, page.request.minimumMs);return false;};
  for (const [ms, message] of [[1500, '录像至少需要1.5秒，请重新录制'], [0, '录像时间过短，请重新录制']]) {
    page.phase = 'recording';
    page.request.minimumMs = ms;
    page.camera.configure = async () => t.mock.timers.tick(3000);
    page.stop();
    await page.work;
    await page.work;
    assert.equal(page.phase, 'ready');
    assert.equal(page.hintText(), message);
    t.mock.timers.tick(2500);
    assert.equal(page.hintText(), '长按录像');
  }
  tap();
  page.close();
  t.mock.timers.tick(3000);
  assert.equal(page.recordHint, '长按录像，松开结束');
});
