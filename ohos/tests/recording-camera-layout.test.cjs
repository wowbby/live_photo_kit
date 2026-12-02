const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');
const ts = require('typescript');

const source = fs.readFileSync('ohos/src/main/ets/media/RecordingCamera.ets', 'utf8');
const compiled = ts.transpileModule(source, {
  compilerOptions: {target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS}
}).outputText;

async function setup(sensorAngle = 90) {
  const state = { rotation: 0, rects: [], recordingAngles: [], zoom: [], flash: [] };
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
    createPreviewOutput(profile) { state.preview = profile.size; return {async release() {}}; },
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
  const camera = new exports.RecordingCamera({}, surface, {videoPath: 'test.mp4'}, () => {}, () => {});
  camera.resizePreview(1000, 2000);
  await camera.configure();
  return {camera, state};
}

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
