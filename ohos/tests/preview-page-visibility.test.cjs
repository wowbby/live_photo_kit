const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const { test } = require('node:test');
const ts = require('typescript');

function setup() {
  let source = fs.readFileSync(process.env.PREVIEW_SOURCE || 'ohos/src/main/ets/components/MovingPhotoPreview.ets', 'utf8');
  source = source.slice(0, source.indexOf('  build()')) + '}';
  source = source.replace(/^import .*;\n/gm, '').replace('@Component', '')
    .replace('export struct', 'export class').replace(/@Prop @Watch\('[^']+'\) /g, '')
    .replace(/@State /g, '');
  const calls = [];
  const module = { exports: {} };
  class VideoController {
    pause() { calls.push('pause'); }
    start() { calls.push('start'); }
    stop() { calls.push('stop'); }
  }
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS } }).outputText,
    { module, exports: module.exports, VideoController, getContext: () => ({ eventHub: { on() {}, off() {} } }),
      PreviewSession: { playOnce: true, finish() {} } });
  return { component: new module.exports.MovingPhotoPreview(), calls };
}

test('covered preview pauses and foreground cannot resume a hidden page', () => {
  const { component: page, calls } = setup();
  page.playing = true;
  page.pageVisible = false;
  page.pageVisibilityChanged();
  page.foregroundListener();
  assert.deepEqual(calls, ['pause']);
  page.pageVisible = true;
  page.pageVisibilityChanged();
  assert.deepEqual(calls, ['pause', 'start']);
});

test('page show while ability is backgrounded waits for ability foreground', () => {
  const { component: page, calls } = setup();
  page.playing = true;
  page.backgroundListener();
  page.pageVisible = true;
  page.pageVisibilityChanged();
  assert.deepEqual(calls, ['pause']);
  page.foregroundListener();
  assert.deepEqual(calls, ['pause', 'start']);
  page.completedOnce = true;
  page.resumeOnForeground = true;
  page.pageVisibilityChanged();
  assert.deepEqual(calls, ['pause', 'start']);
});

test('entry forwards native page lifecycle through component visibility', () => {
  const host = fs.readFileSync('example/ohos/entry/src/main/ets/pages/MovingPhotoPreview.ets', 'utf8');
  assert.match(host, /onPageHide\(\).*?this\.pageVisible = false/s);
  assert.match(host, /onPageShow\(\).*?this\.pageVisible = true/s);
  assert.match(host, /MovingPhotoPreview\(\{ pageVisible: this\.pageVisible \}\)/);
});
