const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');
const ts = require('typescript');

const source = fs.readFileSync('ohos/src/main/ets/media/RecordingCamera.ets', 'utf8');
const compiled = ts.transpileModule(source, {
  compilerOptions: {target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS}
}).outputText;

async function setup(sensorAngle = 90, cameraSession = false) {
  const state = { transforms: [], rotation: 0, rects: [], recordingAngles: [], zoom: [], flash: [] };
  const device = { cameraPosition: 1, cameraOrientation: sensorAngle };
  const video = { size: {width: 1280, height: 720}, frameRateRange: {min: 30, max: 30} };
  const previewProfiles = [{ size: {width: 1280, height: 800} }, { size: {width: 1920, height: 1080} }];
  const session = { beginConfig() {}, addInput() {}, addOutput() {}, async commitConfig() {}, async start() {},
    async stop() {}, async release() {}, getZoomRatioRange: () => [1, 3], setZoomRatio: ratio => state.zoom.push(ratio),
    isFlashModeSupported: () => true, setFlashMode: mode => state.flash.push(mode) };
  const manager = {
    getSupportedCameras: () => [device],
    getSupportedOutputCapability: () => ({videoProfiles: [video], previewProfiles, photoProfiles: [{format:1, size:{width:3200,height:2400}}]}),
    createCameraInput: () => ({async open() {}, async close() {}}),
    createSession: () => session,
    createPreviewOutput(profile) { state.preview = profile.size; return {async release() {},
      getPreviewRotation: angle => (sensorAngle + 360 - angle) % 360,
      setPreviewRotation: (angle, lock) => state.transforms.push([angle, lock])}; },
    createPhotoOutput: () => ({async release() {}}),
    createVideoOutput: () => ({
      getVideoRotation: displayAngle => (sensorAngle + displayAngle) % 360,
      async start() {}, async release() {}
    })
  };
  const recorder = {
    on() {}, off() {}, async release() {}, async prepare(config) { state.profile = config.profile; },
    async getInputSurface() { return 'encoder'; },
    async updateRotation(angle) { state.recordingAngles.push(angle); },
    async start() {}
  };
  const deps = {
    '@ohos.multimedia.camera': { getCameraManager: () => manager, CameraPosition: { CAMERA_POSITION_BACK: 1 },
      SceneMode: { NORMAL_VIDEO: 0, NORMAL_PHOTO:1 }, CameraFormat:{CAMERA_FORMAT_JPEG:1},
      FlashMode:{FLASH_MODE_ALWAYS_OPEN:2,FLASH_MODE_OPEN:1,FLASH_MODE_CLOSE:0} },
    '@ohos.multimedia.media': {createAVRecorder: async () => recorder, AudioSourceType: {}, VideoSourceType: {},
      ContainerFormatType: {}, CodecMimeType: {}},
    '@ohos.file.fs': {OpenMode: {}, open: async () => ({fd: 1}), close: async () => {}},
    '@ohos.display': {getDefaultDisplaySync: () => ({rotation: state.rotation})},
    '@ohos.deviceInfo': {sdkApiVersion: 17}
  };
  const exports = {};
  vm.runInNewContext(compiled, {exports, require: id => ({default: deps[id]})});
  const surface = {getXComponentSurfaceId: () => 'camera', setXComponentSurfaceRect: rect => state.rects.push({...rect})};
  const camera = new exports.RecordingCamera({}, surface, {videoPath: 'test.mp4', cameraSession}, () => {}, () => {});
  camera.resizePreview(1000, 2000);
  await camera.configure();
  return {camera, state};
}

test('the active flash vector uses the app accent', () => {
  const icon = fs.readFileSync('ohos/src/main/resources/base/media/live_photo_flash.svg', 'utf8');
  assert.match(icon, /stroke="#13BDC0"/i);
});

test('a mixed still retains live controls, while a retake clears the previous settings', async () => {
  const {camera, state} = await setup();
  assert.equal(camera.setZoom(3), true);
  assert.equal(camera.setLight(true), true);
  await camera.release();
  await camera.configure(true, true);
  assert.deepEqual(state.zoom, [1,3,3]);
  assert.deepEqual(state.flash, [0,2,1]);
  await camera.release();
  await camera.configure();
  await camera.release();
  await camera.configure(true, true);
  assert.equal(state.zoom.at(-1),1);
  assert.deepEqual(state.flash,[0,2,1,0,0]);
});

test('portrait camera uses the full 9:16 image and chooses a preview with the recording aspect', async () => {
  const {state} = await setup();
  assert.deepEqual(state.preview, {width: 1920, height: 1080});
  assert.deepEqual(state.rects.at(-1), {offsetX: 0, offsetY: 111, surfaceWidth: 1000, surfaceHeight: 1778});
  assert.equal(state.profile.videoFrameWidth, 1280);
  assert.equal(state.profile.videoFrameHeight, 720);
});

test('surface follows sensor mounting, screen rotation and a resized window', async () => {
  for (const angle of [0, 90, 180, 270]) {
    const {camera, state} = await setup(angle);
    for (const rotation of [0, 1, 2, 3]) {
      state.rotation = rotation;
      camera.resizePreview(1600, 900);
      const quarterTurn = (angle + 90 * rotation) % 180 === 90;
      assert.deepEqual(state.rects.at(-1), quarterTurn
        ? {offsetX: 547, offsetY: 0, surfaceWidth: 506, surfaceHeight: 900}
        : {offsetX: 0, offsetY: 0, surfaceWidth: 1600, surfaceHeight: 900});
    }
    const rectCount = state.rects.length;
    camera.resizePreview(0, 0);
    assert.equal(state.rects.length, rectCount);
  }
});

test('encoder orientation uses the display at shutter time and does not resize the viewfinder', async () => {
  const {camera, state} = await setup();
  state.rotation = 1;
  camera.resizePreview(1600, 900);
  const rectCount = state.rects.length;
  await camera.start();
  assert.deepEqual(state.recordingAngles, [180]);
  assert.equal(state.rects.length, rectCount);
});

test('a zero-duration take never reaches review, even with no configured minimum', async () => {
  const exports = {};
  let duration = '0', size = 64, releases = 0, closes = 0;
  const deps = {
    '@ohos.multimedia.camera': {getCameraManager: () => ({})},
    '@ohos.multimedia.media': {createAVMetadataExtractor: async () => ({
      async fetchMetadata() {return {duration};},
      async release() {releases++;}
    })},
    '@ohos.file.fs': {
      OpenMode: {}, open: async () => ({fd: 2}), stat: async () => ({size}),
      close: async file => {assert.equal(file.fd, 2);closes++;}
    }
  };
  vm.runInNewContext(compiled, {exports, require: id => ({default: deps[id]})});
  const camera = new exports.RecordingCamera({}, {}, {videoPath: 'test.mp4', cameraSession: true}, () => {}, () => {});
  camera.file = {fd: 1};
  assert.equal(await camera.meetsMinimum(0), false);
  duration = '1';
  assert.equal(await camera.meetsMinimum(0), true);
  duration = '1499';
  assert.equal(await camera.meetsMinimum(1500), false);
  duration = '1500';
  assert.equal(await camera.meetsMinimum(1500), true);
  size = 0;
  assert.equal(await camera.meetsMinimum(0), false);
  assert.equal(closes, 5);
  assert.equal(releases, 5);
});

test('camera session zoom clamps arbitrary pinch values, legacy controls keep the preset stops', async () => {
  const {camera, state} = await setup(90, true);
  assert.equal(camera.setZoom(1.64),true);
  assert.equal(camera.zoomRatio(),1.64);
  camera.setZoom(50);
  camera.setZoom(.1);
  assert.equal(camera.setZoom(Number.NaN),false);
  assert.deepEqual(state.zoom,[1,1.64,3,1]);
  assert.equal((await setup()).camera.setZoom(1.64),false);
});

test('unfolding and refolding synchronizes the preview transform and aspect on the live surface', async () => {
  const {camera,state} = await setup(90,true);
  camera.resizePreview(1264,1463);
  assert.deepEqual(state.transforms.at(-1),[90,false]);
  assert.deepEqual(state.rects.at(-1),{offsetX:0,offsetY:-392,surfaceWidth:1264,surfaceHeight:2247});
  state.rotation=1;
  camera.resizePreview(2584,1440);
  assert.deepEqual(state.transforms.at(-1),[0,false]);
  assert.deepEqual(state.rects.at(-1),{offsetX:12,offsetY:0,surfaceWidth:2560,surfaceHeight:1440});
  state.rotation=0;
  camera.resizePreview(1264,1463);
  assert.deepEqual(state.transforms.at(-1),[90,false]);
  assert.deepEqual(state.rects.at(-1),{offsetX:0,offsetY:-392,surfaceWidth:1264,surfaceHeight:2247});
});

test('arbitrary viewports use a centered uniform scale after all four rotations', () => {
  const exports = {};
  vm.runInNewContext(compiled,{exports, require: () => ({default:{}})});
  const viewports = [[375,812],[320,470],[393,294],[1280,1280],[1264,1463],[2584,1443],[1828,2199],
    [1536,1408],[701,892],[1439,596],[432.5,807.25],[1920,1080],[701,892],[375,812]];
  for (const [width,height] of viewports) {
    for (const size of [{width:1280,height:720},{width:1920,height:1080},{width:1600,height:1200}]) {
      for (const angle of [0,90,180,270]) {
        for (const modern of [true,false]) {
          const {surfaceWidth:w,surfaceHeight:h,offsetX:x,offsetY:y} =
            exports.previewSurfaceRect(width,height,size,angle,modern);
          const sourceW = angle % 180 ? size.height : size.width;
          const sourceH = angle % 180 ? size.width : size.height;
          const fill = modern && width < height;
          // Rounded pixels should differ by at most half a pixel per axis.
          assert.ok(Math.abs(w*sourceH - h*sourceW) <= (sourceW+sourceH)/2);
          assert.ok(Math.abs(x+w/2-width/2) <= .5 && Math.abs(y+h/2-height/2) <= .5);
          assert.ok(Math.abs(w-width)<=.5 || Math.abs(h-height)<=.5);
          assert.ok(fill ? w >= width-.5 && h >= height-.5 : w <= width+.5 && h <= height+.5);
        }
      }
    }
  }
});
