const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');
const ts = require('typescript');

function createPicker(t, maximum, initialUris, requestGrant, requestId, editable = false, mediaType = 'image', limits = [], sdkApiVersion = 17) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'ohos-edited-preview-'));
  t.after(() => fs.rmSync(root, {recursive:true,force:true}));
  const source = fs.readFileSync('ohos/src/main/ets/media/EmbeddedPhotoPicker.ets','utf8').split('\n@Builder')[0];
  const code = ts.transpileModule(source,{compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
  const storage = new Map(), replacements = [], authorized = [], module = {exports:{}};
  const native = {PlatformView:class {}, PlatformViewFactory:class {}, MethodChannel:class {setMethodCallHandler(){} invokeMethod(){}}, StandardMessageCodec:{INSTANCE:{}}};
  const picker = { PickerOptions:class {}, PickerController:class {
    setData(type, value){ this.lastData = [type, value]; }
    setPhotoBrowserItem(uri, range){ this.lastBrowser = [uri, range]; }
    setPhotoBrowserUIElementVisibility(){}
    async setMovingPhotoState(state){ this.motionState = state; }
    replacePhotoPickerPreview(uri,path,cb){replacements.push(path);cb(null);}
  }, PickerColorMode:{LIGHT:1,DARK:2}, PhotoBrowserUIElement:{BACK_BUTTON:1},
    PhotoBrowserRange:{SELECTED_ONLY:1}, SelectMode:{SINGLE_SELECT:0,MULTI_SELECT:1}, DataType:{SET_SELECTED_URIS:'set', SET_ALBUM_URI:'album'} };
  const sessionModule = {exports:{}};
  const sessionSource = fs.readFileSync('ohos/src/main/ets/media/PhotoSourceSession.ets','utf8');
  vm.runInNewContext(ts.transpileModule(sessionSource,{compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText,
    {exports:sessionModule.exports,Set});
  const draftModule={exports:{}};
  const draftSource=fs.readFileSync('ohos/src/main/ets/media/DraftSession.ets','utf8');
  vm.runInNewContext(ts.transpileModule(draftSource,{compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText,{
    exports:draftModule.exports,require:()=>({default:{lstatSync:fs.lstatSync,readTextSync:p=>fs.readFileSync(p,'utf8')}})
  });
  const colors = {};
  const colorsSource = fs.readFileSync('ohos/src/main/ets/media/MediaColors.ets', 'utf8');
  vm.runInNewContext(ts.transpileModule(colorsSource, {compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText,
    {exports: colors});
  vm.runInNewContext(code,{module,exports:module.exports,Map,AppStorage:{
    setOrCreate:(k,v)=>storage.set(k,v),get:k=>storage.get(k)
  },require(id) {
    if (id==='./PhotoSourceSession') return sessionModule.exports;
    if (id==='./DraftSession') return draftModule.exports;
    if (id==='./MediaColors') return colors;
    if (id==='@ohos/flutter_ohos') return native;
    if (id.endsWith('PhotoPickerComponent')) return picker;
    if (id.endsWith('AlbumPickerComponent')) return {AlbumPickerOptions:class {}};
    if (id.endsWith('multimedia.media')) return {default:{createAVMetadataExtractor: async () => ({fetchMetadata:async()=>({duration:'1250', videoWidth:'100', videoHeight:'100'}),release:async()=>{}})}};
    if (id.endsWith('deviceInfo')) return {default:{sdkApiVersion}};
    if (id.endsWith('photoAccessHelper')) return {default:{PhotoViewMIMETypes:{IMAGE_TYPE:1,VIDEO_TYPE:2,IMAGE_VIDEO_TYPE:3,MOVING_PHOTO_IMAGE_TYPE:4}, FilterOperator:{LESS_THAN_OR_EQUAL_TO:0},
      PhotoSubtype:{MOVING_PHOTO:3}, GridLevel:{SPACIOUS:0,STANDARD:1}, MovingPhotoBadgeStateType:{MOVING_PHOTO_ENABLED:1, MOVING_PHOTO_DISABLED:2},
      getPhotoAccessHelper: () => ({requestPhotoUrisReadPermission: requestGrant, release: async () => {}})}};
    if (id.endsWith('file.fs')) return {default:{OpenMode:{READ_ONLY:0}, open:async()=>({fd:1}), stat:async()=>({size:120}), close:async()=>{}, lstatSync:fs.lstatSync,readTextSync:p=>fs.readFileSync(p,'utf8')}};
    return {default:{getUriFromPath:p=>p}};
  }});
  const sessions=sessionModule.exports.PhotoSourceSession;
  if (requestId) sessions.begin(requestId,'album',mediaType,maximum);
  const view=new module.exports.EmbeddedPhotoPickerFactory(()=>({filesDir:root}),{},uri=>authorized.push(uri))
    .create({},3,new Map([['maxAssets',maximum],['albumMode', mediaType === 'video' ? 'videoOnly' : 'photoOnly'],['selectedUris',initialUris],['selectionRequestId',requestId],['editableAlbum',editable], ...limits]));
  view.controllerReady();
  t.after(() => view.dispose());
  return {root, view, replacements, authorized, sessions};
}

test('photo wall styles only the photo grid and preserves dark preview and URI grants', t => {
  const wall = [['photoWallAlbum', true], ['photoWallAccent', '#FF23CBD3'], ['photoWallBackground', '#FFF7F7FA']];
  const {view, authorized} = createPicker(t, 9, [], undefined, undefined, false, 'image', wall, 26);
  assert.equal(view.options.uiComponentColorMode, 1);
  assert.equal(view.options.photoBrowserBackgroundColorMode, 2);
  assert.equal(view.options.gridPinchMode.defaultGridLevel, 0);
  assert.equal(view.options.gridMargin.left, 12);
  assert.deepEqual(authorized, []);
  const normal = createPicker(t, 9, [], undefined, undefined, false, 'image', [], 26).view;
  const video = createPicker(t, 1, [], undefined, undefined, false, 'video', wall, 26).view;
  assert.equal(view.options.checkBoxColor, '#FF23CBD3');
  assert.equal(normal.options.checkBoxColor, '#FF13BDC0');
  assert.equal(video.options.checkBoxColor, normal.options.checkBoxColor);
  const older = createPicker(t, 9, [], undefined, undefined, false, 'image', wall, 17).view;
  assert.equal(older.options.uiComponentColorMode, undefined);
  assert.equal(older.options.gridPinchMode, undefined);
});

test('native browser controls only the current moving photo on API 23+ and never grants URI access', async t => {
  const a = 'file://media/Photo/1', b = 'file://media/Photo/2';
  for (const [api, allowLivePhoto] of [[22, true], [23, false], [23, true]]) {
    const {view, authorized} = createPicker(t, 3, [], undefined, undefined, false, 'image',
      [['allowLivePhoto', allowLivePhoto]], api);
    const setMotion = (uri, enabled) => new Promise((success, error) => view.onMethodCall({
      method: 'setBrowserMotion', argument: key => ({uri, enabled})[key]
    }, {success, error}));
    view.browserChanged({uri:a, photoSubType:3});
    assert.equal(await setMotion(b, false), false);
    const supported = api >= 23 && allowLivePhoto;
    assert.equal(await setMotion(a, false), supported);
    assert.equal(view.controller.motionState, supported ? 2 : undefined);
    if (supported) {
      assert.equal(await setMotion(a, true), true);
      assert.equal(view.controller.motionState, 1);
    }
    view.browserChanged({uri:b, photoSubType:0});
    assert.equal(await setMotion(b, true), false);
    view.exitBrowser();
    assert.equal(await setMotion(a, false), false);
    assert.deepEqual(authorized, []);
  }
});

test('quick confirmation only registers the current URI after its explicit system grant', async t => {
  const a = 'file://media/Photo/1', b = 'file://media/Photo/2';
  let resolve, requests = 0;
  const {view, authorized} = createPicker(t, 3, [], uris => {
    assert.deepEqual(Array.from(uris), [a]);
    requests++;
    return new Promise(done => { resolve = done; });
  });
  const confirm = uri => new Promise((success, reject) => view.onMethodCall(
    {method: 'authorizeCurrent', argument: () => uri}, {success, error: reject}));
  view.browserChanged({uri:a});
  assert.equal(await confirm(b), false);
  assert.equal(requests, 0);
  let pending = confirm(a);
  resolve([]);
  assert.equal(await pending, false);
  pending = confirm(a);
  view.browserChanged({uri:b});
  resolve([a]);
  assert.equal(await pending, false);
  assert.deepEqual(authorized, []);
  view.browserChanged({uri:a});
  pending = confirm(a);
  resolve([a]);
  assert.equal(await pending, true);
  assert.deepEqual(authorized, [a]);
  view.selected(b);
  assert.equal(await confirm(a), false);
  assert.equal(requests, 3);
});

test('single selection replaces its previous URI and tolerates the old deselect callback', t => {
  const a = 'file://media/Photo/1', b = 'file://media/Photo/2';
  const {view} = createPicker(t, 1, [a]);
  assert.equal(view.options.selectMode, 0);
  assert.equal(view.options.checkBoxColor, '#FF13BDC0');
  assert.equal(view.options.checkboxTextColor, '#FFFFFFFF');
  view.selected(b);
  view.deselected(a);
  let uris;
  view.onMethodCall({method:'getState'}, {success: state => {uris = state.get('uris');}});
  assert.deepEqual(Array.from(uris), [b]);
});

test('only selected assets and owned edit files can replace the displayed thumbnail', t => {
  const uri = 'file://media/Photo/1';
  const {root,view,replacements} = createPicker(t,9,[uri]);
  const session=path.join(root,'exports','.photo_kit_drafts','session_test');
  const edited=path.join(session,'photo_edit_1','edited.png');
  fs.mkdirSync(path.dirname(edited),{recursive:true});
  fs.writeFileSync(edited,'edited image');
  const replace=(p,id=uri)=>{
    let status;
    view.onMethodCall({method:'replacePreview',argument:k=>k==='assetId'?id:p},
      {success:()=>{status='ok';},error:code=>{status=code;}});
    return status;
  };
  assert.equal(replace(edited),'picker_failed');
  fs.writeFileSync(path.join(session,'.owner.json'),JSON.stringify({owner:'live_photo_kit',schemaVersion:1}));
  assert.equal(replace(edited),'ok');
  assert.equal(replace(edited,'file://media/Photo/2'),'picker_failed');
  fs.symlinkSync(path.dirname(edited),path.join(session,'photo_edit_alias'));
  assert.equal(replace(path.join(session,'photo_edit_alias','edited.png')),'picker_failed');
  assert.equal(replace(session+'/../session_test/photo_edit_1/edited.png'),'picker_failed');
  assert.equal(replace(null),'ok');
  assert.deepEqual(replacements,[edited,uri]);
});
test('only native selections from the active component visit can be passed to a host as original Photos URIs', async t => {
  const a='file://media/Photo/9/moving.heic', b='file://media/Photo/10/large.mov', c='file://media/Photo/11/unknown';
  const {view,sessions} = createPicker(t,3,[c], async uris => uris,'visit');
  const accepts=(ids) => sessions.acceptsAlbum('visit',ids);
  assert.equal(accepts([c]),false,'restored or synthetic checkboxes do not grant access');
  view.selected(a);view.selected(b);
  assert.equal(accepts([b,a]),true);
  assert.equal(accepts([a,a]),false);
  assert.equal(sessions.acceptsAlbum('old',[a]),false);
  view.deselected(a);assert.equal(accepts([a]),false);
  view.deleted([{uri:b}]);assert.equal(accepts([b]),false);
  sessions.end('visit');sessions.begin('next','album','image',3);
  view.selected(a);assert.equal(sessions.acceptsAlbum('next',[a]),false);
});
test('embedded Photos supports 500 URI grants without authorizing initial or Dart-synchronized checkboxes', t => {
  const uris=Array.from({length:500},(_,i)=>'file://media/Photo/'+(i+1));
  const {view,sessions,authorized}=createPicker(t,500,[],undefined,'many');
  assert.equal(view.options.maxSelectNumber,500);
  view.onMethodCall({method:'syncSelection',argument:key=>key==='uris'?[uris[0]]:0},
    {success(){},error:(code,msg)=>assert.fail(code+': '+msg)});
  assert.equal(sessions.acceptsAlbum('many',[uris[0]]),false);
  view.deselected(uris[0]);
  uris.forEach(uri=>view.selected(uri));
  assert.equal(sessions.acceptsAlbum('many',uris),true);
  assert.deepEqual(authorized,[],'host selections must not evict ordinary component library entries');
  view.deselected(uris[0]);
  assert.equal(sessions.acceptsAlbum('many',uris),false);
});

test('editable host grants support a full album without entering the ordinary 128-item cache', t => {
  const {view,sessions,authorized} = createPicker(t,500,[],undefined,'editing',true);
  const uris = Array.from({length:500},(_,i)=>'file://media/Photo/'+(i+1));
  assert.equal(sessions.allowsEditing(uris[0]),false);
  uris.forEach(uri=>view.selected(uri));
  assert.equal(sessions.acceptsAlbum('editing',uris),true);
  assert.ok(uris.every(uri=>sessions.allowsEditing(uri)));
  assert.deepEqual(authorized,[]);
  view.deselected(uris[10]);
  assert.equal(sessions.allowsEditing(uris[10]),false);
  sessions.end('editing');
  assert.ok(uris.every(uri=>!sessions.allowsEditing(uri)));
});
test('reference-only host selections never authorize component inspection', t => {
  const {view,sessions} = createPicker(t,1,[],undefined,'references');
  const uri='file://media/Photo/1';
  view.selected(uri);
  assert.equal(sessions.acceptsAlbum('references',[uri]),true);
  assert.equal(sessions.allowsEditing(uri),false);
});

function invoke(view, method, args = {}) {
  return new Promise((resolve, reject) => view.onMethodCall(
    {method, argument: key => args[key]},
    {success: resolve, error: (_, msg) => reject(new Error(msg)), notImplemented: () => reject(new Error(method))}));
}

test('album changes retain selected URIs and a selected-only preview knows its initial item', async t => {
  const uri = 'file://media/Photo/17';
  const {view} = createPicker(t, 1, []);
  view.selected(uri);
  await invoke(view, 'setAlbumChooser', {visible:true});
  assert.equal((await invoke(view, 'getState')).get('choosingAlbum'), true);
  view.albumSelected({albumName:'Camera', uri:'file://media/PhotoAlbum/4'});
  const state = await invoke(view, 'getState');
  assert.equal(state.get('albumName'), 'Camera');
  assert.equal(state.get('choosingAlbum'), false);
  assert.deepEqual(Array.from(state.get('uris')), [uri]);
  assert.deepEqual(view.controller.lastData, ['album','file://media/PhotoAlbum/4']);
  await invoke(view, 'previewSelected');
  view.enterBrowser();
  assert.equal((await invoke(view,'getState')).get('uri'), uri);
  assert.deepEqual(view.controller.lastBrowser, [uri,1]);
});

test('checkbox grant inside a single-item browser identifies the current item without a swipe callback', async t => {
  const {view} = createPicker(t, 1, []);
  view.enterBrowser();
  view.selected('file://media/Photo/2');
  assert.equal((await invoke(view, 'getState')).get('uri'), 'file://media/Photo/2');
  view.exitBrowser();
  assert.equal((await invoke(view, 'getState')).get('uri'), null);
});

test('duration verification requires an active grant even for a restored checkbox', async t => {
  const uri = 'file://media/Photo/17';
  const {view,sessions} = createPicker(t, 1, [uri], undefined, 'video-1', false, 'video');
  const check = () => invoke(view, 'checkVideoForCompletion', {uri});
  assert.match(await check(), /重新勾选/);
  view.selected(uri);
  assert.equal(await check(), null);
  sessions.end('video-1');
  assert.match(await check(), /重新勾选/);
});

function boundedVideoPicker(t) {
  const {view,sessions} = createPicker(t, 1, [], undefined, 'video-qa', false, 'video',
    [['minVideoSeconds',2],['maxVideoSeconds',4]]);
  const replies = [], events = [];
  view.readVideoDurationMs = uri => new Promise(resolve => replies.push({uri,resolve}));
  view.channel.invokeMethod = (name,event) => { if(name==='selectionChanged') events.push(event); };
  const last = () => events.at(-1);
  const resolve = async (index, ms) => {
    replies[index].resolve(ms);
    await new Promise(done=>setImmediate(done));
  };
  return {view, replies, last, resolve, accepts: uri=>sessions.acceptsAlbum('video-qa',[uri])};
}

test('rejected grid and preview selections are unchecked; system echoes cannot change the previous grant', async t => {
  const {view,last,resolve,replies,accepts} = boundedVideoPicker(t);
  const good='file://media/Photo/11', short='file://media/Photo/12', long='file://media/Photo/13';
  view.selected(short);
  assert.equal(last().get('checkingVideo'),true);
  assert.equal(accepts(short),false);
  await resolve(0,1499);
  assert.match(last().get('message'),/不能少于 2 秒/);
  assert.deepEqual(Array.from(view.controller.lastData[1]),[]);
  view.deselected(short); // system echo from the rollback
  assert.match(last().get('message'),/不能少于/);
  view.selected(good);
  await resolve(1,1500); // rounds to the inclusive minimum
  assert.equal(accepts(good),true);
  view.enterBrowser();view.selected(long);view.deselected(good);
  await resolve(2,4500);
  assert.match(last().get('message'),/不能超过 4 秒/);
  assert.deepEqual(Array.from(last().get('uris')),[good]);
  assert.deepEqual(Array.from(view.controller.lastData[1]),[good]);
  view.deselected(long);view.selected(good);
  assert.equal(replies.length,3);
  assert.equal(accepts(long),false);assert.equal(accepts(good),true);
});

test('out-of-order and cancelled metadata reads do not reselect a rejected video', async t => {
  const {view,last,resolve,accepts} = boundedVideoPicker(t);
  const first='file://media/Photo/21', next='file://media/Photo/22';
  view.selected(first);view.selected(next);
  await resolve(1,4499); // rounds to the inclusive maximum
  await resolve(0,9999);
  assert.deepEqual(Array.from(last().get('uris')),[next]);
  assert.equal(accepts(first),false);assert.equal(accepts(next),true);
  view.deselected(next);
  view.selected(first);view.deselected(first);
  await resolve(2,3000);
  assert.deepEqual(Array.from(last().get('uris')),[]);
  assert.equal(accepts(first),false);
});

test('confirmation re-reads the file, clears the expired grant and allows immediate reselection', async t => {
  const {view,last,resolve,accepts}=boundedVideoPicker(t);
  const uri='file://media/Photo/31';
  view.selected(uri);await resolve(0,3000);
  const check=invoke(view,'checkVideoForCompletion',{uri});
  await resolve(1,5000);
  assert.match(await check,/不能超过/);assert.equal(accepts(uri),false);
  assert.deepEqual(Array.from(last().get('uris')),[]);
  view.selected(uri);await resolve(2,4000);
  const accepted=invoke(view,'checkVideoForCompletion',{uri});
  await resolve(3,4000);
  assert.equal(await accepted,null);assert.equal(accepts(uri),true);
});

test('the custom media grid uses the app accent for photos, videos and mixed selection', t => {
  for (const [mode,mime] of [['photoOnly',1],['videoOnly',2],['photoAndVideo',3]]) {
    const settings=[['albumMode',mode],['usePhotoWallGrid',true],['photoWallAccent','#FF13BDC0'],['gridInset',15]];
    const {view}=createPicker(t,9,[],undefined,undefined,false,'image',settings,26);
    assert.equal(view.options.MIMEType,mime);
    assert.equal(view.options.checkBoxColor,'#FF13BDC0');
    assert.equal(view.options.checkboxTextColor,'#FFFFFFFF');
    assert.equal(view.options.gridMargin.left,15);
    assert.equal(view.options.gridMargin.right,15);
    assert.equal(view.options.gridPinchMode.defaultGridLevel,0);
    assert.equal(view.options.uiComponentColorMode,2);
    assert.equal(view.options.backgroundColor,'#FF111516');
  }
});

test('local grid margins respect the SDK, provided inset and legacy routes', t => {
  const options = (settings, sdk) =>
    createPicker(t,9,[],undefined,undefined,false,'image',settings,sdk).view.options;
  const local = [['usePhotoWallGrid',true],['gridInset',18],['photoWallAccent','#FF26D0D4']];
  assert.equal(options(local,13).gridMargin,undefined);
  assert.equal(options(local,14).checkBoxColor,'#FF26D0D4');
  assert.equal(options(local,14).gridMargin.left,18);
  assert.equal(options([['gridInset',18]],26).gridMargin,undefined);
  assert.equal(options([['usePhotoWallGrid',true]],26).gridMargin,undefined);
});
