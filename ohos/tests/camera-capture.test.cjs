// Production ArkTS with SDK-shaped adapters and real temporary filesystem effects.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');
const ts = require('typescript');
function setup(t) {
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'ohos-camera-'));
  const context={filesDir:path.join(root,'files'),cacheDir:path.join(root,'cache'),applicationInfo:{accessTokenId:17}};
  fs.mkdirSync(context.filesDir);fs.mkdirSync(context.cacheDir);
  const folder=path.join(context.filesDir,'.photo_kit_drafts','session_test');fs.mkdirSync(folder,{recursive:true});fs.writeFileSync(path.join(folder,'.owner.json'),JSON.stringify({owner:'live_photo_kit',schemaVersion:1}));
  const destination=path.join(folder,'capture.jpg'), album=path.join(root,'album.jpg');
  const state={cameraCount:1,picks:0,saves:0,releaseCount:0,copyError:false,profile:null,requests:[],opened:false};
  const jpg=Buffer.from([255,216,255,224,1,2,3,255,217]);
  const native={
    OpenMode:{READ_ONLY:0,READ_WRITE:2,WRITE_ONLY:1,CREATE:fs.constants.O_CREAT,NOFOLLOW:fs.constants.O_NOFOLLOW,TRUNC:fs.constants.O_TRUNC},
    readTextSync:p=>fs.readFileSync(p,'utf8'),accessSync:fs.existsSync,lstatSync:fs.lstatSync,statSync:p=>{const info=typeof p==='number'?fs.fstatSync(p):fs.statSync(p);return Object.assign(info,{mtime:info.mtimeMs,ctime:info.ctimeMs});},
    openSync:(p,mode)=>({fd:fs.openSync(p=== 'file://media/Photo/created'?album:p,mode)}),
    closeSync:f=>fs.closeSync(typeof f==='number'?f:f.fd),unlinkSync:fs.unlinkSync,
    readSync:(fd,buffer)=>fs.readSync(fd,new Uint8Array(buffer),0,buffer.byteLength,0),
    copyFile:async (src,dst)=>{if(state.copyError)throw new Error('disk full');fs.writeFileSync(dst,fs.readFileSync(src));},
    fsync:async fd=>fs.fsyncSync(fd)
  };
  state.pick=async profile=>{fs.writeFileSync(destination,jpg);return {resultCode:0,resultUri:profile.saveUri,mediaType:'photo'};};
  state.dialog=async()=>{fs.writeFileSync(album,'');return ['file://media/Photo/created'];};
  state.create=async()=>{fs.writeFileSync(album,'');return 'file://media/Photo/created';};
  const sessionModule = {exports:{}};
  const sessionSource = fs.readFileSync('ohos/src/main/ets/media/PhotoSourceSession.ets','utf8');
  vm.runInNewContext(ts.transpileModule(sessionSource,{compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText,
    {exports:sessionModule.exports,Set});
  const draftModule={exports:{}};
  const draftSource=fs.readFileSync('ohos/src/main/ets/media/DraftSession.ets','utf8');
  vm.runInNewContext(ts.transpileModule(draftSource,{compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText,{
    exports:draftModule.exports,require:()=>({default:{lstatSync:fs.lstatSync,readTextSync:p=>fs.readFileSync(p,'utf8')}})
  });
  const module={exports:{}};
  const source=fs.readFileSync('ohos/src/main/ets/media/CameraCapture.ets','utf8');
  vm.runInNewContext(ts.transpileModule(source,{compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText,{module,exports:module.exports,Map,Set,Promise,Error,Number,Uint8Array,ArrayBuffer,
    wrapBuilder:builder=>builder,
    require(id){if(id==='./PhotoSourceSession')return sessionModule.exports;
      if(id==='./DraftSession')return draftModule.exports;
      if(id==='./CaptureRoute')return {CaptureRequest:class {}, CaptureRoute:{open:async()=>{state.opened=true;return null;},releaseCover(){}}};
      if(id==='@ohos.abilityAccessCtrl')return {default:{GrantStatus:{PERMISSION_GRANTED:0},createAtManager:()=>({
        checkAccessTokenSync:(token,permission)=>{assert.equal(token,17);assert.equal(permission,'ohos.permission.WRITE_IMAGEVIDEO');return state.writeGranted?0:-1;},
        requestPermissionsFromUser:async (_,names)=>{
          state.requests.push(Array.from(names));
          return {authResults:names.map(name=>name===state.denied?-1:0)};
      }})}};
      return {default: id==='@ohos.file.fs'?native:id==='@ohos.file.fileuri'?{getUriFromPath:p=>`file://local${p}`}:
      id==='@ohos.multimedia.camera'?{getCameraManager:()=>({getSupportedCameras:()=>Array(state.cameraCount).fill({})}),CameraPosition:{CAMERA_POSITION_BACK:1}}:
      id==='@ohos.multimedia.cameraPicker'?{PickerMediaType:{PHOTO:'photo'},pick:async(ctx,types,profile)=>{state.picks++;state.profile=profile;assert.deepEqual(Array.from(types),['photo']);return state.pick(profile);}}:
      id==='@ohos.file.photoAccessHelper'?{PhotoType:{IMAGE:1,VIDEO:2},getPhotoAccessHelper:()=>({
        createAsset:(type,ext)=>{assert.equal(type,2);assert.equal(ext,'mp4');state.creations=(state.creations||0)+1;return state.create();},
        showAssetsCreationDialog:async (...args)=>{state.saves++;return state.dialog(...args);},release:async()=>state.releaseCount++})}:
      id==='@ohos.multimedia.image'?{createImageSource:()=>({getImageInfo:async()=>({size:{width:32,height:24},mimeType:'image/jpeg'}),release:async()=>{}})}:{} };}
  });
  const capture=new module.exports.CameraCapture(context);
  t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
  return {sessions:sessionModule.exports.PhotoSourceSession,state,capture,newCapture:()=>new module.exports.CameraCapture(context),destination,album,root,context,jpg};
}
const camera='ohos.permission.CAMERA', microphone='ohos.permission.MICROPHONE';
function openCamera(s,mode='videoOnly',cameraSession=true) {
  const videoPath=path.join(path.dirname(s.destination),'recording.mp4');
  return s.capture.capture(s.destination,false,mode,videoPath,60000,false,'使用',cameraSession);
}
for(const mode of ['photoOnly','photoAndVideo'])test(mode+' opens with only the camera permission',async t=>{
  const s=setup(t);
  s.state.denied=microphone;
  assert.equal(await openCamera(s,mode),null);
  assert.deepEqual(s.state.requests,[[camera]]);
  assert.equal(s.state.opened,true);
});
test('video-only asks for the microphone only after camera approval',async t=>{
  const s=setup(t);
  const pending=openCamera(s);
  assert.deepEqual(s.state.requests,[[camera]]);
  assert.equal(await pending,null);
  assert.deepEqual(s.state.requests,[[camera],[microphone]]);
  assert.equal(s.state.opened,true);
});
for(const denied of [camera,microphone])test('video-only stops immediately on denial of '+denied,async t=>{
  const s=setup(t);
  s.state.denied=denied;
  await assert.rejects(openCamera(s),e=>e.code==='permission_denied');
  assert.deepEqual(s.state.requests,denied===camera?[[camera]]:[[camera],[microphone]]);
  assert.equal(s.state.opened,false);
});
test('detaching during camera permission stops the microphone request',async t=>{
  const s=setup(t);
  const pending=openCamera(s);
  s.capture.dispose();
  await assert.rejects(pending,e=>e.code==='capture_cancelled');
  assert.deepEqual(s.state.requests,[[camera]]);
  assert.equal(s.state.opened,false);
});
test('ending a host visit during camera permission stops the microphone request',async t=>{
  const s=setup(t);
  s.sessions.begin('host','camera','video',1);
  const pending=openCamera(s,'videoOnly',false);
  s.sessions.end('host');
  assert.equal(await pending,null);
  assert.deepEqual(s.state.requests,[[camera]]);
  assert.equal(s.state.opened,false);
});
test('sandbox saveUri is always explicit; default capture never calls album APIs',async t=>{
  const s=setup(t);const result=await s.capture.capture(s.destination,false);
  assert.equal(s.state.profile.saveUri,`file://local${s.destination}`);assert.equal(s.state.saves,0);
  assert.equal(result.get('path'),s.destination);assert.equal(result.get('mimeType'),'image/jpeg');
  assert.equal(result.get('bytes'),s.jpg.length);assert.equal(result.get('width'),32);assert.equal(result.get('height'),24);
  assert.equal(result.get('albumSaved'),false);assert.deepEqual(fs.readFileSync(s.destination),s.jpg);
});
test('cancel cleans up provisional file',async t=>{
  const s=setup(t);s.state.pick=async()=>({resultCode:-1,resultUri:'',mediaType:'photo'});
  assert.equal(await s.capture.capture(s.destination,false),null);assert.equal(fs.existsSync(s.destination),false);
});
test('album opt-in requires successful copy and retains local photo',async t=>{
  const s=setup(t);const result=await s.capture.capture(s.destination,true);
  assert.equal(result.get('albumSaved'),true);assert.equal(s.state.saves,1);assert.equal(s.state.releaseCount,1);
  assert.deepEqual(fs.readFileSync(s.album),s.jpg);assert.deepEqual(fs.readFileSync(s.destination),s.jpg);
});
for(const mode of ['decline','copy failure','permission denial'])test(`album ${mode} preserves captured photo and reports warning`,async t=>{
  const s=setup(t);if(mode==='decline')s.state.dialog=async()=>[];
  if(mode==='copy failure')s.state.copyError=true;
  if(mode==='permission denial')s.state.dialog=async()=>{throw Object.assign(new Error('denied'),{code:201});};
  const result=await s.capture.capture(s.destination,true);
  assert.equal(result.get('albumSaved'),false);assert.ok(result.get('albumSaveError'));assert.deepEqual(fs.readFileSync(s.destination),s.jpg);
});
test('invalid paths, linked parents and existing files are never overwritten',async t=>{
  const s=setup(t);fs.writeFileSync(s.destination,'keep');
  for(const target of [s.destination,path.join(s.root,'outside.jpg'),`${s.context.filesDir}/../outside.jpg`,`${s.context.filesDir}//x.jpg`])
    await assert.rejects(s.capture.capture(target,false),e=>e.code==='invalid_argument');
  const link=path.join(s.context.filesDir,'link');fs.symlinkSync(s.root,link);
  await assert.rejects(s.capture.capture(`${link}/evil.jpg`,false),e=>e.code==='invalid_argument');
  assert.equal(fs.readFileSync(s.destination,'utf8'),'keep');assert.equal(s.state.picks,0);
});
test('no camera reports unavailable before picker is launched',async t=>{
  const s=setup(t);s.state.cameraCount=0;
  await assert.rejects(s.capture.capture(s.destination,false),e=>e.code==='camera_unavailable');assert.equal(s.state.picks,0);
});
test('permission errors remain errors and cleanup destination',async t=>{
  const s=setup(t);s.state.pick=async()=>{throw Object.assign(new Error('denied'),{code:201});};
  await assert.rejects(s.capture.capture(s.destination,false),e=>e.code==='permission_denied');assert.equal(fs.existsSync(s.destination),false);
});
test('malformed or unexpected output cannot be delivered',async t=>{
  const s=setup(t);s.state.pick=async profile=>{fs.writeFileSync(s.destination,'png');return {resultCode:0,resultUri:profile.saveUri,mediaType:'photo'};};
  await assert.rejects(s.capture.capture(s.destination,false));assert.equal(fs.existsSync(s.destination),false);
});
test('single flight survives detach; late result is cleaned without album side effect',async t=>{
  const s=setup(t);let finish;s.state.pick=profile=>new Promise(resolve=>{finish=()=>{fs.writeFileSync(s.destination,s.jpg);resolve({resultCode:0,resultUri:profile.saveUri,mediaType:'photo'});};});
  const pending=s.capture.capture(s.destination,true);await Promise.resolve();
  await assert.rejects(s.capture.capture(path.join(s.context.cacheDir,'other.jpg'),false),e=>e.code==='busy');
  s.capture.dispose();const other=s.newCapture();
  await assert.rejects(other.capture(path.join(s.context.cacheDir,'other.jpg'),false),e=>e.code==='busy');
  finish();await assert.rejects(pending,e=>e.code==='capture_cancelled');
  assert.equal(fs.existsSync(s.destination),false);assert.equal(s.state.saves,0);
});
test('draft roots nested below filesDir are accepted and owner marker is mandatory',async t=>{
  const s=setup(t);const parent=path.join(s.context.filesDir,'exports','.photo_kit_drafts','session_nested');fs.mkdirSync(parent,{recursive:true});
  const target=path.join(parent,'capture.jpg');
  await assert.rejects(s.capture.capture(target,false),e=>e.code==='invalid_argument');
  fs.writeFileSync(path.join(parent,'.owner.json'),JSON.stringify({owner:'another_library',schemaVersion:1}));
  await assert.rejects(s.capture.capture(target,false),e=>e.code==='invalid_argument');
  fs.writeFileSync(path.join(parent,'.owner.json'),JSON.stringify({owner:'live_photo_kit',schemaVersion:1}));
  s.state.pick=async profile=>{fs.writeFileSync(target,s.jpg);return {resultCode:0,resultUri:profile.saveUri,mediaType:'photo'};};
  assert.equal((await s.capture.capture(target,false)).get('path'),target);
});
test('destroyed ability waiting for album confirmation never copies or reports success',async t=>{
  const s=setup(t);let finish;
  s.state.dialog=()=>new Promise(resolve=>{finish=()=>resolve(['file://media/Photo/created']);});
  const pending=s.capture.capture(s.destination,true);
  for(let i=0;i<10&&!finish;i++)await Promise.resolve();
  assert.ok(finish);s.capture.dispose();finish();
  await assert.rejects(pending,e=>e.code==='capture_cancelled');
  assert.equal(fs.existsSync(s.destination),false);assert.equal(fs.existsSync(s.album),false);assert.equal(s.state.releaseCount,1);
});
test('dangling destination symlink is rejected without following or removing it',async t=>{
  const s=setup(t);const victim=path.join(s.root,'victim.jpg');fs.symlinkSync(victim,s.destination);
  await assert.rejects(s.capture.capture(s.destination,false),e=>e.code==='invalid_argument');
  assert.equal(fs.existsSync(victim),false);assert.equal(fs.lstatSync(s.destination).isSymbolicLink(),true);
});
test('unexpected picker URI is never imported or saved to album',async t=>{
  const s=setup(t);s.state.pick=async()=>({resultCode:0,resultUri:'file://media/Photo/unexpected',mediaType:'photo'});
  await assert.rejects(s.capture.capture(s.destination,true),e=>e.code==='capture_failed');
  assert.equal(s.state.saves,0);assert.equal(fs.existsSync(s.destination),false);
});
test('a cancelled capture releases its global gate for a subsequent capture',async t=>{
  const s=setup(t);const original=s.state.pick;s.state.pick=async()=>({resultCode:-1,resultUri:'',mediaType:'photo'});
  assert.equal(await s.capture.capture(s.destination,false),null);s.state.pick=original;
  assert.equal((await s.newCapture().capture(s.destination,false)).get('path'),s.destination);
});

test('recorded review only opens the matching owned recording and pins its file descriptor', t=>{
  const s=setup(t), id='capture-123-1',folder=path.dirname(s.destination);
  const movie=path.join(folder,id+'.mp4'), cover=path.join(folder,id+'.jpg');
  fs.writeFileSync(cover,s.jpg);fs.writeFileSync(movie,'video');
  assert.throws(()=>s.capture.openRecordedReview(id,cover,movie));
  function register() {
    const info=fs.statSync(movie);s.capture.lastRecording=movie;
    s.capture.lastVideoInfo=Object.assign(info,{mtime:info.mtimeMs,ctime:info.ctimeMs});
  }
  register();
  fs.truncateSync(movie,3);
  assert.throws(()=>s.capture.openRecordedReview(id,cover,movie));
  fs.writeFileSync(movie,'video');register();
  assert.throws(()=>s.capture.openRecordedReview('capture-123-2',cover,movie));
  assert.throws(()=>s.capture.openRecordedReview(id,s.destination,movie));
  const pinned=s.capture.openRecordedReview(id,cover,movie);
  try {
    fs.renameSync(movie,movie+'.old');fs.writeFileSync(movie,'replaced');
    assert.throws(()=>s.capture.openRecordedReview(id,cover,movie));
    assert.equal(fs.readFileSync(pinned.fd,'utf8'),'video');
  } finally {fs.closeSync(pinned.fd);}
});
test('component reviews a private draft while a host photo capture retains its system-saved original', async t => {
  const s=setup(t), id='request', captureId='capture-123-4', dest=path.join(path.dirname(s.destination),captureId+'.jpg');
  s.sessions.begin(id,'camera','image',1);
  s.state.pick=async profile => {
    assert.equal(profile.saveUri,undefined);
    fs.writeFileSync(s.album,s.jpg);
    return {resultCode:0,resultUri:'file://media/Photo/created',mediaType:'photo'};
  };
  const result=await s.capture.capture(dest,true);
  assert.deepEqual(fs.readFileSync(dest),s.jpg);
  assert.equal(result.get('albumSaved'),true);
  assert.equal(s.state.saves,0,'no second add-to-Photos prompt');
  assert.equal(s.sessions.savedCapture(id,captureId),'file://media/Photo/created');
  assert.equal(s.sessions.savedCapture('other',captureId),undefined);
  s.sessions.end(id);
  assert.equal(s.sessions.savedCapture(id,captureId),undefined);
});
test('host recordings reuse a held write grant or acquire access just for the selected album copy', async t => {
  for (const state of ['held','missing','revoked']) {
    const s=setup(t), file=path.join(path.dirname(s.destination),'capture-24-1.mp4');
    fs.writeFileSync(file,'movie');
    s.sessions.begin('host','camera','video',1);
    s.state.writeGranted = state !== 'missing';
    if (state==='revoked') s.state.create=async()=>{throw Object.assign(new Error('revoked'),{code:201});};
    const answer=new Map();
    await s.capture.saveIfRequested(answer,file,true,s.sessions.camera('videoOnly'));
    assert.equal(answer.get('albumSaved'),true);
    assert.equal(s.sessions.savedCapture('host','capture-24-1'),'file://media/Photo/created');
    assert.equal(s.state.creations||0,state==='missing'?0:1);
    assert.equal(s.state.saves,state==='held'?0:1);
    assert.equal(fs.readFileSync(s.album,'utf8'),'movie');
    s.sessions.end('host');
  }
});

test('save confirmed media accepts only final JPEG, PNG or MP4 in owned sessions',async t=>{
  const s=setup(t);
  const folder=path.join(path.dirname(s.destination),'photo_edit_one');
  fs.mkdirSync(folder);
  const file=path.join(folder,'edited.png');
  fs.writeFileSync(file,Buffer.from([137,80,78,71,13,10,26,10]));
  const outside=path.join(s.context.filesDir,'outside.jpg');
  fs.writeFileSync(outside,s.jpg);
  const link=path.join(folder,'link.jpg');
  fs.symlinkSync(outside,link);
  await assert.rejects(s.capture.saveConfirmed(outside,false));
  await assert.rejects(s.capture.saveConfirmed(file,true));
  await assert.rejects(s.capture.saveConfirmed(link,false));
  assert.equal(s.state.saves,0);
  const originalDialog=s.state.dialog;
  s.state.dialog=async(paths,configs)=>{
    assert.deepEqual(Array.from(paths),['file://local'+file]);
    assert.equal(configs[0].fileNameExtension,'png');
    return await originalDialog();
  };
  assert.equal(await s.capture.saveConfirmed(file,false),true);
  assert.deepEqual(fs.readFileSync(s.album),fs.readFileSync(file));
  assert.equal(s.state.saves,1);
  s.state.dialog=async()=>[];
  await assert.rejects(s.capture.saveConfirmed(file,false));
  assert.equal(s.state.saves,2);
});
