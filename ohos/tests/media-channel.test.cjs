// Runs production ArkTS through the installed SDK TypeScript transpiler.
// Only device APIs are substituted; filesystem effects use real temporary files.
const fs = require('fs');
const os = require('os');
const path = require('path');
const vm = require('vm');
const assert = require('assert/strict');
const crypto = require('crypto');
const ts = require('typescript');
const tests = [];
const test = (name, body) => tests.push([name, body]);
const uri = n => `file://media/Photo/${n}`;
function setup() {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ohos-media-')));
  const cacheDir = path.join(root, 'cache'); fs.mkdirSync(cacheDir);
  let fixedNow; const Clock=class extends Date {static now(){return fixedNow ?? Date.now();}};
  const timers = new Map(); let timer = 0, reads = 0, queryFailure = false, heldWrite, heldImageWrite, videoMime = 'video/mp4';
  let detachedCallbacks = false, callbackError, imageMime = '';
  const names = new Map(), moving = new Set(), videos = new Set();
  let beforeOpen, afterRead;
  const opened = new Map();
  const stat = p => {
    const s = typeof p === 'number' ? fs.fstatSync(p) : fs.lstatSync(p);
    return {ino:s.ino,size:s.size,mtime:s.mtimeMs,ctime:s.ctimeMs,isFile:()=>s.isFile(),isDirectory:()=>s.isDirectory(),isSymbolicLink:()=>s.isSymbolicLink()};
  };
  const open = (p, mode=0) => {
    const actual=p.startsWith('file://media/') ? path.join(root,'source.jpg') : p;
    beforeOpen?.(actual,mode);
    const fd=fs.openSync(actual,mode);opened.set(fd,actual);
    return {fd,get path(){return fs.realpathSync(actual);}};
  };
  const fileApi = {
    access: async p => fs.existsSync(p), mkdir: async p => fs.mkdirSync(p, {recursive:true}),
    lstatSync: stat, statSync: p=>stat(p), listFileSync: fs.readdirSync,
    rmdirSync: p => fs.rmSync(p, {recursive:true}), unlinkSync: fs.unlinkSync,
    rename: async (from,to) => fs.renameSync(from,to),
    stat: async p => stat(p),
    open: async(p,mode)=>open(p,mode),openSync:open,
    close: async f => {opened.delete(f.fd);fs.closeSync(f.fd);}, closeSync:f=>{opened.delete(f.fd);fs.closeSync(f.fd);},
    read:async(fd,buffer)=>{const n=fs.readSync(fd,Buffer.from(buffer));afterRead?.(opened.get(fd),n);return n;},
    write:async(fd,buffer)=>fs.writeSync(fd,Buffer.from(buffer)),
    copyFile: async (fd,p) => { reads++; fs.writeFileSync(p,fs.readFileSync(fd)); },
    OpenMode: {READ_ONLY:fs.constants.O_RDONLY, WRITE_ONLY:fs.constants.O_WRONLY, CREATE:fs.constants.O_CREAT, TRUNC:fs.constants.O_TRUNC, NOFOLLOW:fs.constants.O_NOFOLLOW}
  };
  fs.writeFileSync(path.join(root, 'source.jpg'), 'source image');
  const native = {PhotoType:{IMAGE:1,VIDEO:2},PhotoKeys:{URI:'uri',PHOTO_SUBTYPE:'subtype',SIZE:'size',WIDTH:'width',HEIGHT:'height',ORIENTATION:'orientation',DATE_TAKEN:'date',DURATION:'duration'}, PhotoSubtype:{MOVING_PHOTO:3}, ResourceType:{IMAGE_RESOURCE:0,VIDEO_RESOURCE:1},DeliveryMode:{HIGH_QUALITY_MODE:1},
    getPhotoAccessHelper:()=>({release(){},getAssets:async ({predicates})=>{
      if(queryFailure) throw Object.assign(new Error('revoked'), {code:201});
      const id=predicates.uri;
      return {getCount:()=>1,close(){},getFirstObject:async()=>({photoType: videos.has(id) ? 2 : 1,displayName:names.get(id)||'photo.jpg',get:key=>key==='subtype'?(moving.has(id)?3:0):1})};
    }}),
    MediaAssetManager:{cancelRequest:async()=>{},requestMovingPhoto:async(ctx,asset,options,handler)=>{
      const photo = {requestContent:(type,p)=>{
        if(type===0 && heldImageWrite) return heldImageWrite(p);
        if(type===1 && heldWrite) return heldWrite(p);
        fs.writeFileSync(p,type===0?'image':'video'); return Promise.resolve();
      }};
      if (detachedCallbacks) {
        // The native adapter invokes the extracted function with no receiver.
        // A thrown JS callback does not reject the already accepted request.
        const notify = handler.onDataPrepared;
        try { notify(photo); } catch (error) { callbackError = error; }
      } else handler.onDataPrepared(photo);
      return 'request';
    }}
  };
  const playerListeners = new Map(); let finishPlayerRelease;
  const player = { state:'idle', width:20, height:20,
    on:(name,callback)=>playerListeners.set(name,callback),
    set fdSrc(value){this.state='initialized';playerListeners.get('stateChange')?.('initialized');},
    prepare:async()=>{}, setVolume(){}, pause:async()=>{},
    release:()=>new Promise(resolve=>{finishPlayerRelease=()=>{player.state='released';resolve();};})
  };
  const loaded = new Map();
  function load(name) {
    if(loaded.has(name)) return loaded.get(name);
    const module={exports:{}}; loaded.set(name,module.exports);
    const source=fs.readFileSync(`ohos/src/main/ets/media/${name}.ets`,'utf8').split('\n@Builder')[0];
    const code=ts.transpileModule(source,{compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
    vm.runInNewContext(code,{module,exports:module.exports,Date:Clock,Map,Set,Promise,Number,Math,XComponentController:class{setXComponentSurfaceRect(){}},
      setTimeout:fn=>{timers.set(++timer,fn);return timer;},clearTimeout:id=>timers.delete(id),
      require(id){
        if(id.startsWith('./'))return load(id.slice(2));
        if(id==='@ohos.file.fs')return {default:fileApi};
        if(id==='@ohos.security.cryptoFramework')return {default:{createMd:()=>{const hash=crypto.createHash('sha256');return {update:async blob=>hash.update(blob.data),digest:async()=>({data:new Uint8Array(hash.digest())})};}}};
        if(id==='@ohos.abilityAccessCtrl') return {default:{GrantStatus:{PERMISSION_GRANTED:0},
          createAtManager:()=>({checkAccessTokenSync:()=>0})}};
        if(id==='@ohos.file.photoAccessHelper')return {default:native};
        if(id==='@ohos.data.dataSharePredicates')return {default:{DataSharePredicates:class{equalTo(k,v){this.uri=v;}}}};
        if(id==='@ohos.file.fileuri')return {default:{getUriFromPath:p=>p}};
        if(id==='@ohos.multimedia.image')return {default:{createImagePacker:()=>({packToFile:async(_,fd)=>fs.writeFileSync(fd,'jpeg cover'),release:async()=>{}}),createImageSource:()=>({getImageInfo:async()=>({size:{width:20,height:20},mimeType:imageMime}),createPixelMap:async()=>({release:async()=>{}}),release:async()=>{}})}};
        if(id==='@ohos.multimedia.media')return {default:{AVImageQueryOptions:{AV_IMAGE_QUERY_NEXT_SYNC:0},createAVImageGenerator:async()=>({fetchFrameByTime:async()=>({release:async()=>{}}),release:async()=>{}}),createAVPlayer:async()=>player,VideoScaleType:{VIDEO_SCALE_TYPE_FIT:0},createAVMetadataExtractor:async()=>({fetchMetadata:async()=>({duration:'1000',videoWidth:'20',videoHeight:'20',trackCount:'1',mimeType:videoMime}),release:async()=>{}})}};
        if(id==='@ohos.window')return {default:{getLastWindow:async()=>({getUIContext:()=>({getRouter:()=>({pushUrl:async()=>{}})})})}};
        if(id==='@ohos/flutter_ohos')return {PlatformView:class{},PlatformViewFactory:class{},StandardMessageCodec:{INSTANCE:{}},MethodChannel:class{setMethodCallHandler(){}}};
        return {default:{}};
      }});
    return module.exports;
  }
  const {MediaChannel}=load('MediaChannel'), {PreviewSession}=load('PreviewSession');
  const channels=[];const newChannel=()=>{const channel=new MediaChannel({cacheDir,filesDir:root,applicationInfo:{accessTokenId:7}},{});channels.push(channel);return channel;};
  const channel=newChannel();
  const inspect=async(n,refresh=false,allowLive=true)=>{channel.authorizePickedUri(uri(n));return channel.inspect(uri(n),refresh,allowLive);};
  const folderCount=()=>fs.existsSync(`${cacheDir}/live_photo_originals`)?fs.readdirSync(`${cacheDir}/live_photo_originals`).length:0;
  const inlineFactory=new (load('InlineMotionView').InlineMotionFactory)(()=>({cacheDir,filesDir:root}),{},()=>channel);
  return {sessions:load('PhotoSourceSession').PhotoSourceSession,channel,newChannel,fileApi,set beforeOpen(v){beforeOpen=v;},set afterRead(v){afterRead=v;},freezeTime:()=>{fixedNow=12345;},inlineFactory,finishPlayerRelease:()=>finishPlayerRelease(),inspect,PreviewSession,root,cacheDir,names,moving,videos,timers,folderCount,set detachedCallbacks(v){detachedCallbacks=v;},get callbackError(){return callbackError;},get reads(){return reads;},set videoMime(v){videoMime=v;},set imageMime(v){imageMime=v;},set queryFailure(v){queryFailure=v;},set heldWrite(v){heldWrite=v;},set heldImageWrite(v){heldImageWrite=v;},cleanup(){for(const c of channels)c.dispose();fs.rmSync(root,{recursive:true,force:true});}};
}
test('photo wall selection authorizes a live pair in the current visit and rejects an expired request',async s=>{
  const id=uri(9);
  s.moving.add(id);
  const authorize=(requestId)=>new Promise((success,reject)=>s.channel.onMethodCall({
    method:'wallAlbumAuthorize', argument:k=>({id,requestId,maxAssets:9})[k]
  },{success,error:(code,message)=>reject(new Error(code+': '+message))}));
  const request='current-wall-visit';
  s.sessions.begin(request,'album','image',9);
  assert.equal(await authorize('stale'),false);
  assert.equal(await authorize(request),true);
  assert.equal(s.sessions.acceptsAlbum(request,[id]),true);
  const pair=await s.channel.inspect(id);
  assert.deepEqual(Array.from(pair.get('resources'),a=>a.get('role')),['originalPhoto','pairedVideo']);
  s.sessions.end(request);
  await assert.rejects(s.channel.inspect(id),/重新选择/);
  assert.equal(await authorize(),true);
  assert.equal((await s.channel.inspect(id)).get('exportReady'),true);
});
test('moving image and video preparation overlap and publish only after both validate',async s=>{
  s.moving.add(uri(1));const starts=[],finish=[];
  s.heldImageWrite=p=>{starts.push('image');return new Promise(resolve=>finish.push(()=>{fs.writeFileSync(p,'image');resolve();}));};
  s.heldWrite=p=>{starts.push('video');return new Promise(resolve=>finish.push(()=>{fs.writeFileSync(p,'video');resolve();}));};
  let delivered=false;const pending=s.inspect(1).then(value=>{delivered=true;return value;});
  for(let i=0;i<40&&starts.length<2;i++)await new Promise(r=>setImmediate(r));
  assert.deepEqual(starts,['image','video'],'video extraction must not wait for the image');
  finish[0]();await new Promise(r=>setImmediate(r));assert.equal(delivered,false);
  finish[1]();const answer=await pending;assert.equal(answer.get('canPreview'),true);assert.equal(answer.get('exportReady'),true);
  assert.deepEqual(Array.from(answer.get('resources'),r=>r.get('role')),['originalPhoto','pairedVideo']);
});
test('still-only moving photo requests only the image and isolates both cached renditions', async s => {
  s.moving.add(uri(1));
  assert.equal((await s.inspect(1)).get('format'), 'movingPhoto');
  let videoReads = 0;
  s.heldWrite = () => { videoReads++; return Promise.reject(new Error('paired video unavailable')); };
  const cover = await s.inspect(1, false, false);
  assert.equal(videoReads, 0);
  assert.equal(cover.get('format'), 'still');
  assert.equal(cover.get('exportReady'), true);
  assert.equal(cover.has('videoPath'), false);
  assert.deepEqual(Array.from(cover.get('resources'), r => r.get('role')), ['originalPhoto']);
  s.heldWrite = undefined;
  assert.equal((await s.inspect(1)).get('format'), 'movingPhoto');
});
test('parallel permission failure waits for the sibling before cleaning and revokes URI',async s=>{
  s.moving.add(uri(1));let finishVideo,target;
  s.heldImageWrite=()=>Promise.reject(Object.assign(new Error('revoked'),{code:201}));
  s.heldWrite=p=>{target=p;return new Promise(resolve=>{finishVideo=()=>{fs.mkdirSync(path.dirname(p),{recursive:true});fs.writeFileSync(p,'late video');resolve();};});};
  let settled=false;const pending=s.inspect(1).then(()=>{settled=true;return undefined;},error=>{settled=true;return error;});
  for(let i=0;i<40&&!finishVideo;i++)await new Promise(r=>setImmediate(r));
  assert.ok(finishVideo,'sibling video request must start');assert.equal(settled,false);
  finishVideo();assert.equal((await pending).code,201);assert.equal(fs.existsSync(target),false);
  await assert.rejects(s.channel.inspect(uri(1)),/重新选择/);assert.equal(s.folderCount(),0);
});
test('early video failure still waits for and retains the validated image',async s=>{
  s.moving.add(uri(1));let finishImage,partialVideo;
  s.heldImageWrite=p=>new Promise(resolve=>{finishImage=()=>{fs.writeFileSync(p,'image');resolve();};});
  s.heldWrite=p=>{partialVideo=p;fs.writeFileSync(p,'partial video');return Promise.reject(new Error('video unavailable'));};
  let settled=false;const pending=s.inspect(1).then(answer=>{settled=true;return answer;});
  for(let i=0;i<40&&!partialVideo;i++)await new Promise(r=>setImmediate(r));assert.ok(partialVideo);assert.equal(settled,false);
  finishImage();const answer=await pending;
  assert.equal(answer.get('canPreview'),false);assert.equal(answer.get('exportReady'),false);
  assert.equal(fs.readFileSync(answer.get('stillPath'),'utf8'),'image');assert.equal(fs.existsSync(partialVideo),false);
  assert.equal(answer.get('metadata').get('decodedImageWidth'),20);assert.equal(answer.get('resources').length,1);
});
test('two parallel pairs hold the four writer slots through timeout and late completion',async s=>{
  const finish=[],targets=[];let active=0,peak=0;
  const hold=p=>{targets.push(p);active++;peak=Math.max(active,peak);return new Promise(resolve=>finish.push(()=>{fs.mkdirSync(path.dirname(p),{recursive:true});fs.writeFileSync(p,'late');active--;resolve();}));};
  s.heldImageWrite=hold;s.heldWrite=hold;s.moving.add(uri(1));s.moving.add(uri(2));
  const first=s.inspect(1).catch(error=>error),second=s.inspect(2).catch(error=>error);
  for(let i=0;i<40&&finish.length<4;i++)await new Promise(r=>setImmediate(r));assert.equal(finish.length,4);
  await assert.rejects(s.inspect(3),/之前的资源读取/);assert.equal(peak,4);
  for(const fn of [...s.timers.values()])fn();await Promise.all([first,second]);
  await assert.rejects(s.inspect(3),/之前的资源读取/);
  for(const done of finish)done();await new Promise(r=>setImmediate(r));
  for(const target of targets)assert.equal(fs.existsSync(target),false);
  assert.equal(s.channel.preparationSlots,0,'all late operations release their reserved capacity');
  s.heldImageWrite=undefined;s.heldWrite=undefined;
  assert.equal((await s.inspect(3)).get('exportReady'),true);assert.equal(peak,4);assert.equal(s.folderCount(),1);
});
test('timeout keeps the shared folder until every native writer has actually settled',async s=>{
  s.moving.add(uri(1));const finish=[],targets=[];
  const hold=p=>{targets.push(p);fs.writeFileSync(p,'writing');return new Promise(resolve=>finish.push(()=>{fs.writeFileSync(p,'late');resolve();}));};
  s.heldImageWrite=hold;s.heldWrite=hold;
  const pending=s.inspect(1).catch(error=>error);
  for(let i=0;i<40&&finish.length<2;i++)await new Promise(r=>setImmediate(r));
  for(const timer of [...s.timers.values()])timer();await pending;
  assert.ok(fs.existsSync(path.dirname(targets[0])),'timing out cannot remove a live writer destination');
  for(const target of targets)assert.ok(fs.existsSync(target),'neither active output file may be removed');
  finish[0]();await new Promise(r=>setImmediate(r));assert.ok(fs.existsSync(path.dirname(targets[0])));
  finish[1]();await new Promise(r=>setImmediate(r));assert.equal(fs.existsSync(path.dirname(targets[0])),false);
});
test('ability disposal keeps parallel write destinations until the last writer settles',async s=>{
  s.moving.add(uri(1));const finish=[],targets=[];
  const hold=p=>{targets.push(p);return new Promise(resolve=>finish.push(()=>{fs.writeFileSync(p,'late');resolve();}));};
  s.heldImageWrite=hold;s.heldWrite=hold;
  const pending=s.inspect(1).catch(error=>error);
  for(let i=0;i<40&&finish.length<2;i++)await new Promise(r=>setImmediate(r));
  s.channel.dispose();assert.ok(fs.existsSync(path.dirname(targets[0])));
  finish[0]();await new Promise(r=>setImmediate(r));assert.ok(fs.existsSync(path.dirname(targets[0])));
  finish[1]();await pending;assert.equal(fs.existsSync(path.dirname(targets[0])),false);
});
test('ability disposal preserves the actual inline player snapshot until native release settles',async s=>{
  s.moving.add(uri(1));const answer=await s.inspect(1);
  const still=answer.get('stillPath'),video=answer.get('videoPath');
  const view=s.inlineFactory.create({},1,new Map([['assetId',uri(1)],['stillPath',still],['videoPath',video],['format','movingPhoto']]));
  view.controller.onSurfaceCreated('surface');for(let i=0;i<8;i++)await new Promise(r=>setImmediate(r));
  s.inlineFactory.disposeViews();s.channel.dispose();for(let i=0;i<8;i++)await new Promise(r=>setImmediate(r));
  assert.ok(fs.existsSync(video),'media disposal must respect a reader awaiting AVPlayer.release');
  s.finishPlayerRelease();for(let i=0;i<8;i++)await new Promise(r=>setImmediate(r));
  assert.equal(fs.existsSync(video),false);assert.equal(s.folderCount(),0);
});
test('reattachment cannot sweep or collide with an older channel inline snapshot',async s=>{
  s.freezeTime();s.moving.add(uri(1));const answer=await s.inspect(1),video=answer.get('videoPath');
  const release=s.channel.retainInlinePreview(uri(1),answer.get('stillPath'),video,'movingPhoto');s.channel.dispose();
  const attached=s.newChannel();attached.authorizePickedUri(uri(2));const fresh=await attached.inspect(uri(2));
  assert.notEqual(path.dirname(fresh.get('stillPath')),path.dirname(video),'new channel needs a distinct folder in the same millisecond');
  assert.ok(fs.existsSync(video),'historical cache sweeping must not touch an older live reader');
  release();assert.equal(fs.existsSync(video),false);assert.ok(fs.existsSync(fresh.get('stillPath')));
});
test('reattachment preserves timed-out old writer destinations until final settlement',async s=>{
  s.moving.add(uri(1));const finish=[],targets=[];
  const hold=p=>{targets.push(p);return new Promise(resolve=>finish.push(()=>{fs.writeFileSync(p,'late');resolve();}));};
  s.heldImageWrite=hold;s.heldWrite=hold;const pending=s.inspect(1).catch(error=>error);
  for(let i=0;i<40&&finish.length<2;i++)await new Promise(r=>setImmediate(r));
  s.channel.dispose();const attached=s.newChannel();attached.authorizePickedUri(uri(2));const fresh=await attached.inspect(uri(2));
  assert.ok(fs.existsSync(path.dirname(targets[0])));for(const done of finish)done();await pending;
  assert.equal(fs.existsSync(path.dirname(targets[0])),false);assert.ok(fs.existsSync(fresh.get('stillPath')));
});
test('native detached moving-photo callback completes the full resource inspection', async s => {
  s.detachedCallbacks = true;
  s.moving.add(uri(1));
  const pending = s.inspect(1);
  // Let all real filesystem/native-adapter promises settle. If the callback
  // failed, fire the actual production timeout so the pending read also ends.
  for (let i = 0; i < 40; i++) await new Promise(r => setImmediate(r));
  for (const timer of [...s.timers.values()]) timer();
  const answer = await pending;
  assert.equal(s.callbackError, undefined, 'resource callback must not require a native receiver');
  assert.equal(answer.get('status'), 'verified');
  assert.equal(answer.get('canPreview'), true);
  assert.ok(fs.existsSync(answer.get('stillPath')));
  assert.ok(fs.existsSync(answer.get('videoPath')));
});
test('standalone video delivers the copied original with a separate generated preview cover', async s => {
  s.videos.add(uri(1));
  const answer = await s.inspect(1);
  assert.equal(answer.get('format'), 'video');
  assert.equal(answer.get('status'), 'verified');
  assert.equal(answer.get('metadata').get('videoDurationMs'), 1000);
  const [cover, video] = answer.get('resources');
  assert.equal(cover.get('isOriginal'), false);
  assert.equal(cover.get('path'), answer.get('stillPath'));
  assert.equal(video.get('isOriginal'), true);
  assert.equal(video.get('mimeType'), 'video/mp4');
  assert.equal(video.get('path'), answer.get('videoPath'));
  assert.deepEqual(fs.readFileSync(video.get('path')), fs.readFileSync(path.join(s.root, 'source.jpg')));
});
test('an invalid standalone video retires the partial folder without delivering a still', async s => {
  s.videos.add(uri(1));
  s.videoMime = 'application/octet-stream';
  await assert.rejects(s.inspect(1), /容器类型/);
  assert.equal(s.folderCount(), 0);
});
test('album resources use decoder MIME for both stills and moving photos',async s=>{
  s.imageMime='image/avif';
  s.moving.add(uri(2));
  for (const id of [1,2]) {
    s.names.set(uri(id),'misleading.jpg');
    const result=await s.inspect(id);
    assert.equal(result.get('resources')[0].get('mimeType'),'image/avif');
  }
  s.imageMime='';
  s.names.set(uri(3),'photo.AVIF');
  assert.equal((await s.inspect(3)).get('resources')[0].get('mimeType'),'image/avif');
});
test('one oversized album still reports cache_full and retires its oversized file',async s=>{
  s.fileApi.copyFile=async (fd,target)=>{
    fs.writeFileSync(target,'x');
    fs.truncateSync(target,256*1024*1024+1);
  };
  s.channel.authorizePickedUri(uri(1));
  const reply=await new Promise(resolve=>s.channel.onMethodCall(
    {method:'inspect',argument:k=>k==='assetId'?uri(1):false},
    {success:value=>resolve({value}),error:(code,message)=>resolve({code,message})}));
  assert.equal(reply.code,'cache_full');
  assert.match(reply.message,/256 MiB/);
  assert.equal(s.folderCount(),0);
});
test('full retained import refuses album delivery and frees space for retry',async s=>{
  const still=path.join(s.root,'source.jpg'), video=path.join(s.root,'video.mp4');
  fs.writeFileSync(video,'video');
  const imported=await s.channel.importLocalPair(still,video);
  const allocation=s.channel.cache.get(imported.get('assetId'));
  // Simulate a full imported allocation without writing 256 MiB per test.
  allocation.folder.bytes=256*1024*1024;
  await assert.rejects(s.inspect(2),/256 MiB/);
  assert.ok(fs.existsSync(imported.get('stillPath')));
  s.channel.releaseImportedPair(imported.get('assetId'));
  const retry=await s.inspect(2);
  assert.ok(retry.get('exportReady') && fs.existsSync(retry.get('stillPath')));
});
test('repeated inspection reuses files; refresh replaces and deletes old directory',async s=>{
  const a=await s.inspect(1), b=await s.inspect(1); assert.equal(a.get('stillPath'),b.get('stillPath')); assert.equal(s.reads,1);
  const c=await s.inspect(1,true); assert.notEqual(c.get('stillPath'),a.get('stillPath')); assert.equal(fs.existsSync(a.get('stillPath')),false); assert.equal(s.folderCount(),1);
});
test('missing cached file causes a new extraction and old directory cleanup',async s=>{
  const a=await s.inspect(1); fs.unlinkSync(a.get('stillPath')); const b=await s.inspect(1); assert.notEqual(a.get('stillPath'),b.get('stillPath'));assert.equal(s.folderCount(),1);
});
test('dot and dot-dot source names never become directory paths',async s=>{
  for(const name of ['.','..']) {s.names.set(uri(name),name);const a=await s.inspect(name);assert.equal(a.get('exportReady'),true);assert.equal(path.basename(a.get('stillPath')),'image_photo.jpg');}
});
test('inspection cache is bounded; recent entries survive ordered eviction',async s=>{
  const a=await s.inspect(0);for(let n=1;n<32;n++)await s.inspect(n); await s.inspect(0); await s.inspect(32);
  assert.equal(s.folderCount(),32);assert.equal(fs.existsSync(a.get('stillPath')),true);
});
test('selected authorization is bounded and survives ordinary deselection',async s=>{
  s.channel.authorizePickedUri(uri(0));for(let n=1;n<129;n++)s.channel.authorizePickedUri(uri(n));
  await assert.rejects(s.channel.inspect(uri(0)),/重新选择|勾选/); assert.equal((await s.channel.inspect(uri(128))).get('exportReady'),true);
});
test('failed refresh removes previous cached resource and releases helper',async s=>{
  const a=await s.inspect(1); s.queryFailure=true; await assert.rejects(s.inspect(1,true),/revoked/);assert.equal(fs.existsSync(a.get('stillPath')),false);
});
test('historical directories are swept before the first extraction',async s=>{
  const old=`${s.cacheDir}/live_photo_originals/old`;fs.mkdirSync(old,{recursive:true});fs.writeFileSync(`${old}/orphan`,'x');await s.inspect(1);assert.equal(fs.existsSync(old),false);
});
test('preview rejects traversal, unregistered pairs and symbolic links',async s=>{
  s.moving.add(uri(1));const a=await s.inspect(1);const good=a.get('videoPath');
  const call=(v,p)=>({argument:key=>key==='videoPath'?v:key==='stillPath'?p:undefined});
  for(const [v,p] of [[good+'/../paired_video.mp4',a.get('stillPath')],[good,'/etc/passwd']]) await assert.rejects(s.channel.preview(call(v,p),{success(){},error(){}}));
  fs.unlinkSync(good);fs.symlinkSync(path.join(s.root,'source.jpg'),good);await assert.rejects(s.channel.preview(call(good,a.get('stillPath')),{success(){},error(){}}));
});
test('active preview pins old resources through refresh until preview finishes',async s=>{
  s.moving.add(uri(1));const a=await s.inspect(1);await s.channel.preview({argument:k=>a.get(k)},{success(){},error(){}});
  await s.inspect(1,true);assert.equal(fs.existsSync(a.get('videoPath')),true);s.PreviewSession.finish();assert.equal(fs.existsSync(a.get('videoPath')),false);
});
test('timed out late write cannot recreate retained orphan or replace next generation',async s=>{
  s.moving.add(uri(1));let complete, target;
  s.heldWrite=p=>{target=p;return new Promise(resolve=>{complete=()=>{fs.mkdirSync(path.dirname(p),{recursive:true});fs.writeFileSync(p,'late');resolve();};});};
  const pending=s.inspect(1);for(let i=0;i<40&&!complete;i++)await new Promise(r=>setImmediate(r));assert.ok(complete);
  for(const fn of [...s.timers.values()])fn();await assert.rejects(pending,/失效|超时/);s.heldWrite=undefined;const next=await s.inspect(1,true);complete();await new Promise(r=>setImmediate(r));
  assert.equal(fs.existsSync(target),false);assert.equal(fs.existsSync(next.get('videoPath')),true);assert.equal(s.folderCount(),1);
});
test('incomplete image remains editable but the next inspection retries and replaces it',async s=>{
  s.moving.add(uri(1));s.heldWrite=()=>Promise.reject(new Error('missing video'));
  const partial=await s.inspect(1);assert.equal(partial.get('status'),'incomplete');assert.equal(partial.get('exportReady'),false);assert.equal(fs.existsSync(partial.get('stillPath')),true);
  s.heldWrite=undefined;const complete=await s.inspect(1);assert.equal(complete.get('status'),'verified');assert.equal(fs.existsSync(partial.get('stillPath')),false);assert.equal(s.folderCount(),1);
});
test('a failed pair refresh preserves only the partial cover until recovery without reporting it as a new result',async s=>{
  s.moving.add(uri(1));s.heldWrite=()=>Promise.reject(new Error('missing video'));
  const partial=await s.inspect(1),cover=partial.get('stillPath');
  s.heldImageWrite=()=>Promise.reject(new Error('image temporarily unavailable'));
  const failed=await s.inspect(1,true);
  assert.equal(failed.get('status'),'incomplete');assert.equal(failed.has('stillPath'),false);
  assert.equal(failed.get('exportReady'),false);assert.equal(failed.get('canPreview'),false);
  assert.equal(fs.existsSync(cover),true);assert.equal(s.folderCount(),1);
  s.heldImageWrite=undefined;s.heldWrite=undefined;
  const recovered=await s.inspect(1,true);
  assert.equal(recovered.get('status'),'verified');assert.notEqual(recovered.get('stillPath'),cover);
  assert.equal(fs.existsSync(cover),false);assert.equal(s.folderCount(),1);
});

test('a revoked read during pair refresh removes the old partial cover and its authorization',async s=>{
  s.moving.add(uri(1));s.heldWrite=()=>Promise.reject(new Error('missing video'));
  const partial=await s.inspect(1);
  s.heldImageWrite=()=>Promise.reject(Object.assign(new Error('revoked'),{code:201}));
  await assert.rejects(s.inspect(1,true),/revoked/);
  assert.equal(fs.existsSync(partial.get('stillPath')),false);assert.equal(s.folderCount(),0);
  await assert.rejects(s.channel.inspect(uri(1)),/重新选择/);
});

test('permission failure clears authorization until a new system selection',async s=>{
  await s.inspect(1);s.queryFailure=true;await assert.rejects(s.inspect(1,true));s.queryFailure=false;
  await assert.rejects(s.channel.inspect(uri(1)),/重新选择/);assert.equal((await s.inspect(1)).get('exportReady'),true);
});
test('expired authorization is rejected even while cached bytes exist',async s=>{
  const a=await s.inspect(1);s.channel.selected.set(uri(1),Date.now()-25*60*60*1000);
  await assert.rejects(s.channel.inspect(uri(1)),/重新选择/);assert.equal(fs.existsSync(a.get('stillPath')),false);
});
test('dispose releases retained resources and rejects new inspections',async s=>{
  const a=await s.inspect(1);s.channel.dispose();assert.equal(fs.existsSync(a.get('stillPath')),false);await assert.rejects(s.channel.inspect(uri(1)),/关闭/);
});
test('dispose during a native write reaps its late file',async s=>{
  s.moving.add(uri(1));let complete,target;s.heldWrite=p=>{target=p;return new Promise(resolve=>{complete=()=>{fs.mkdirSync(path.dirname(p),{recursive:true});fs.writeFileSync(p,'late');resolve();};});};
  const pending=s.inspect(1);for(let i=0;i<40&&!complete;i++)await new Promise(r=>setImmediate(r));assert.ok(complete);s.channel.dispose();complete();await assert.rejects(pending,/失效/);assert.equal(fs.existsSync(target),false);
});
test('four timed-out writers bound retries until the system actually finishes',async s=>{
  const settle=[];s.heldWrite=p=>new Promise(resolve=>settle.push(resolve));
  for(let n=0;n<4;n++) {s.moving.add(uri(n));const pending=s.inspect(n);for(let i=0;i<40&&settle.length<n+1;i++)await new Promise(r=>setImmediate(r));for(const fn of [...s.timers.values()])fn();await assert.rejects(pending);}
  await assert.rejects(s.inspect(9),/之前的资源读取/);for(const resolve of settle)resolve();await new Promise(r=>setImmediate(r));s.heldWrite=undefined;assert.equal((await s.inspect(9)).get('exportReady'),true);
});
test('export leases keep refreshed files alive until the final token is released',async s=>{
  const a=await s.inspect(1);const call=(method,args)=>new Promise((resolve,reject)=>s.channel.onMethodCall({method,argument:k=>args[k]},{success:resolve,error:(code,message)=>reject(new Error(message)),notImplemented:()=>reject(new Error('not implemented'))}));
  const args={assetId:uri(1),stillPath:a.get('stillPath'),videoPath:null};
  const first=await call('retainResources',args),second=await call('retainResources',args);assert.equal(typeof first,'string');assert.notEqual(first,second);
  const b=await s.inspect(1,true);assert.equal(fs.existsSync(a.get('stillPath')),true);
  await call('releaseResources',{token:first});assert.equal(fs.existsSync(a.get('stillPath')),true);
  await call('releaseResources',{token:second});assert.equal(fs.existsSync(a.get('stillPath')),false);assert.equal(fs.existsSync(b.get('stillPath')),true);
});
test('retained historical snapshot can be retained and played again after refresh',async s=>{
  s.moving.add(uri(1));
  const first=await s.inspect(1);
  const args={assetId:uri(1),stillPath:first.get('stillPath'),videoPath:first.get('videoPath')};
  const retain=()=>s.channel.retainResources({argument:key=>args[key]});
  const token=retain();
  const next=await s.inspect(1,true);
  const secondLease=retain();
  const releaseInline=s.channel.retainInlinePreview(args.assetId,args.stillPath,args.videoPath,'movingPhoto');
  assert.throws(()=>s.channel.retainInlinePreview(uri(2),args.stillPath,args.videoPath,'movingPhoto'));
  assert.throws(()=>s.channel.retainInlinePreview(uri(1),args.stillPath,next.get('videoPath'),'movingPhoto'));
  assert.throws(()=>s.channel.retainInlinePreview(uri(1),args.stillPath,args.videoPath,'portableMotion'));
  s.channel.releaseResources(token);
  s.channel.releaseResources(secondLease);
  assert.ok(fs.existsSync(args.stillPath));
  releaseInline();
  assert.equal(fs.existsSync(args.stillPath),false);
  assert.throws(retain);
});
for (const expiry of ['LRU', 'age']) test(`retained media remains playable after source grant expires by ${expiry}`, async s => {
  const id = uri(1);
  s.moving.add(id);
  const asset = await s.inspect(1);
  const argument = key => asset.get(key);
  const token = s.channel.retainResources({argument});
  if (expiry === 'LRU') {
    for (let i = 2; i <= 130; i++) s.channel.authorizePickedUri(uri(i));
  } else {
    s.channel.selected.set(id, Date.now() - 25 * 60 * 60 * 1000);
  }
  await assert.rejects(s.channel.inspect(id), /重新选择/);
  assert.throws(() => s.channel.retainInlinePreview(uri(5), argument('stillPath'), argument('videoPath'), 'movingPhoto'));
  const done = s.channel.retainInlinePreview(id, argument('stillPath'), argument('videoPath'), 'movingPhoto');
  await s.channel.preview({argument}, {success() {}, error() {}});
  s.channel.releaseResources(token);
  s.PreviewSession.finish();
  assert.ok(fs.existsSync(argument('videoPath')));
  done();
  assert.equal(fs.existsSync(argument('videoPath')), false);
});
test('nine distinct photo snapshots can stay retained together through refresh',async s=>{
  const call=(method,args)=>new Promise((resolve,reject)=>s.channel.onMethodCall({method,argument:k=>args[k]},{success:resolve,error:(code,message)=>reject(new Error(message)),notImplemented:()=>reject(new Error('not implemented'))}));
  const snapshots=[];
  for(let n=0;n<9;n++) {
    const asset=await s.inspect(n);
    const token=await call('retainResources',{assetId:uri(n),stillPath:asset.get('stillPath'),videoPath:null});
    snapshots.push({n,path:asset.get('stillPath'),token});
  }
  assert.equal(new Set(snapshots.map(item=>item.path)).size,9);
  assert.equal(new Set(snapshots.map(item=>item.token)).size,9);
  for(const item of snapshots) {
    await s.inspect(item.n,true);
    assert.equal(fs.readFileSync(item.path,'utf8'),'source image');
  }
  for(const item of snapshots) {
    await call('releaseResources',{token:item.token});
    assert.equal(fs.existsSync(item.path),false);
  }
});
test('export leases reject the thirty-third token and admit another after release',async s=>{
  const call=(method,args)=>new Promise((resolve,reject)=>s.channel.onMethodCall({method,argument:k=>args[k]},{success:resolve,error:(code,message)=>reject(new Error(message)),notImplemented:()=>reject(new Error('not implemented'))}));
  const asset=await s.inspect(1);
  const args={assetId:uri(1),stillPath:asset.get('stillPath'),videoPath:null};
  const tokens=[];
  for(let n=0;n<32;n++) tokens.push(await call('retainResources',args));
  assert.equal(new Set(tokens).size,32);
  await assert.rejects(call('retainResources',args),/多个导出/);
  await call('releaseResources',{token:tokens.shift()});
  tokens.push(await call('retainResources',args));
  assert.equal(new Set(tokens).size,32);
  await assert.rejects(call('retainResources',args),/多个导出/);
  for(const token of tokens) await call('releaseResources',{token});
  assert.equal(s.channel.exportLeases.size,0);
});
test('export lease rejects unregistered paths and incomplete resources',async s=>{
  const a=await s.inspect(1);const call=args=>new Promise((resolve,reject)=>s.channel.onMethodCall({method:'retainResources',argument:k=>args[k]},{success:resolve,error:(code,message)=>reject(new Error(message)),notImplemented:()=>reject(new Error('not implemented'))}));
  await assert.rejects(call({assetId:uri(1),stillPath:'/etc/passwd'}),/失效|完整/);
  s.moving.add(uri(2));s.heldWrite=()=>Promise.reject(new Error('missing'));const partial=await s.inspect(2);
  await assert.rejects(call({assetId:uri(2),stillPath:partial.get('stillPath')}),/失效|完整/);
});
test('overlapping retries cannot exceed the remaining native-writer capacity',async s=>{
  const settle=[];s.heldWrite=p=>new Promise(resolve=>settle.push(resolve));
  for(let n=0;n<3;n++) {s.moving.add(uri(n));const pending=s.inspect(n);for(let i=0;i<40&&settle.length<n+1;i++)await new Promise(r=>setImmediate(r));for(const fn of [...s.timers.values()])fn();await assert.rejects(pending);}
  s.moving.add(uri(4));s.moving.add(uri(5));const last=s.inspect(4);const overflow=s.inspect(5);
  let rejected=false;const checked=overflow.then(()=>{},()=>{rejected=true;});
  for(let i=0;i<40;i++)await new Promise(r=>setImmediate(r));
  // Settle any unexpectedly admitted writers too, so a failing test leaves no pending operation.
  for(const resolve of settle)resolve();await Promise.allSettled([last,checked]);assert.equal(rejected,true);assert.equal(settle.length,4);
});
test('failed video delivery removes its unregistered partial file but retains the image',async s=>{
  s.moving.add(uri(1));let partialPath;
  s.heldWrite=p=>{partialPath=p;fs.writeFileSync(p,'partially written video');return Promise.reject(new Error('video delivery failed'));};
  const answer=await s.inspect(1);assert.equal(answer.get('status'),'incomplete');assert.equal(answer.get('exportReady'),false);
  assert.equal(fs.readFileSync(answer.get('stillPath'),'utf8'),'image');assert.equal(answer.get('resources').length,1);assert.equal(fs.existsSync(partialPath),false);
  assert.deepEqual(fs.readdirSync(path.dirname(answer.get('stillPath'))),[path.basename(answer.get('stillPath'))]);
});
test('an image named paired_video.mp4 never shares the video output path',async s=>{
  s.names.set(uri(1),'paired_video.mp4');s.moving.add(uri(1));const answer=await s.inspect(1);
  assert.equal(answer.get('status'),'verified');assert.notEqual(answer.get('stillPath'),answer.get('videoPath'));
  const names=Array.from(answer.get('resources'),resource=>resource.get('name'));assert.deepEqual(names,['image_paired_video.mp4','paired_video.mp4']);
  assert.equal(fs.readFileSync(answer.get('stillPath'),'utf8'),'image');assert.equal(fs.readFileSync(answer.get('videoPath'),'utf8'),'video');
});
test('QuickTime metadata determines video resource MIME and extension without transcoding',async s=>{
  s.videoMime='video/quicktime';s.moving.add(uri(1));const answer=await s.inspect(1);
  assert.equal(answer.get('status'),'verified');
  const video=answer.get('resources').find(r=>r.get('role')==='pairedVideo');
  assert.equal(video.get('mimeType'),'video/quicktime');assert.equal(video.get('name'),'paired_video.mov');
  assert.equal(path.basename(answer.get('videoPath')),'paired_video.mov');
  assert.equal(fs.readFileSync(video.get('path'),'utf8'),'video');
  assert.equal(answer.get('metadata').get('videoMimeType'),video.get('mimeType'));
  assert.deepEqual(fs.readdirSync(path.dirname(video.get('path'))).sort(),['image_photo.jpg','paired_video.mov']);
});
test('MP4 and WebM metadata remain consistent with registered resource names',async s=>{
  for(const [n,mime,ext] of [[1,'video/mp4','mp4'],[2,'video/webm','webm']]) {
    s.videoMime=mime;s.moving.add(uri(n));const answer=await s.inspect(n);
    assert.equal(answer.get('exportReady'),true);
    const video=answer.get('resources').find(r=>r.get('role')==='pairedVideo');
    assert.equal(video.get('mimeType'),mime);assert.equal(video.get('name'),`paired_video.${ext}`);
  }
});
test('missing or codec-only MIME never becomes a fabricated MP4 resource',async s=>{
  for(const [n,mime] of [[1,undefined],[2,''],[3,'video/avc'],[4,'application/octet-stream']]) {
    s.videoMime=mime;s.moving.add(uri(n));const answer=await s.inspect(n);
    assert.equal(answer.get('status'),'incomplete');assert.equal(answer.get('exportReady'),false);
    assert.equal(answer.get('resources').length,1);assert.equal(answer.get('videoPath'),undefined);
    assert.deepEqual(fs.readdirSync(path.dirname(answer.get('stillPath'))),['image_photo.jpg']);
  }
});
test('inline preview validates asset, format and exact cache snapshot and holds it until release',async s=>{
  s.moving.add(uri(1));const a=await s.inspect(1);const still=a.get('stillPath'),video=a.get('videoPath');
  assert.equal(typeof s.channel.retainInlinePreview,'function');
  for(const args of [[uri(2),still,video,'movingPhoto'],[uri(1),still,video,'still'],[uri(1),still,video+'/../x','movingPhoto']]) {
    assert.throws(()=>s.channel.retainInlinePreview(...args));
  }
  const release=s.channel.retainInlinePreview(uri(1),still,video,'movingPhoto');
  await s.inspect(1,true);assert.equal(fs.existsSync(video),true);
  release();assert.equal(fs.existsSync(video),false);release();
  assert.throws(()=>s.channel.retainInlinePreview(uri(1),still,video,'movingPhoto'));
});
test('portable pair import works without gallery authorization and leases outlive route close',async s=>{
  const image=path.join(s.root,'source.jpg'),video=path.join(s.root,'movie.mp4');fs.writeFileSync(video,'movie');
  const a=await s.channel.importLocalPair(image,video);
  assert.equal(a.get('format'),'portableMotion');assert.equal(a.get('canPreview'),true);
  const release=s.channel.retainInlinePreview(a.get('assetId'),a.get('stillPath'),a.get('videoPath'),'portableMotion');
  fs.unlinkSync(image);fs.unlinkSync(video);
  s.channel.releaseImportedPair(a.get('assetId'));assert.equal(fs.existsSync(a.get('videoPath')),true);
  release();assert.equal(fs.existsSync(a.get('videoPath')),false);assert.equal(s.folderCount(),0);
});
test('portable import rejects outside files, traversal and duplicate pair',async s=>{
  const image=path.join(s.root,'source.jpg');
  await assert.rejects(s.channel.importLocalPair(image,image));
  await assert.rejects(s.channel.importLocalPair('/etc/hosts',image));
  await assert.rejects(s.channel.importLocalPair(s.root+'/../source.jpg',image));
  assert.equal(s.folderCount(),0);
});
test('portable imports reserve a total byte budget before copying and release reservations',async s=>{
  const image=path.join(s.root,'source.jpg'),video=path.join(s.root,'movie.mp4');fs.writeFileSync(video,'movie');
  s.channel.importedSizes.set('occupied',256*1024*1024);
  await assert.rejects(s.channel.importLocalPair(image,video),/256 MiB/);
  assert.equal(s.folderCount(),0);
  s.channel.importedSizes.clear();
  const a=await s.channel.importLocalPair(image,video);
  assert.equal(s.channel.importedSizes.size,1);
  s.channel.releaseImportedPair(a.get('assetId'));
  assert.equal(s.channel.importedSizes.size,0);
  s.videoMime='application/octet-stream';
  await assert.rejects(s.channel.importLocalPair(image,video));
  assert.equal(s.channel.importedSizes.size,0);
});

const invokeImport = (s,args) => new Promise(resolve => s.channel.onMethodCall({method:'importLocalPair',argument:k=>args[k]}, {success:value=>resolve({value}),error:code=>resolve({code})}));
test('portable import reports typed busy, invalid_argument and cache_full errors',async s=>{
  const stillPath=path.join(s.root,'source.jpg'),videoPath=path.join(s.root,'movie.mp4');fs.writeFileSync(videoPath,'movie');
  s.channel.preparationSlots=4;assert.equal((await invokeImport(s,{stillPath,videoPath})).code,'busy');s.channel.preparationSlots=0;
  for(const args of [{expectedStillSha256:'xyz'},{expectedVideoSha256:7},{expectedStillBytes:1.2},{expectedVideoBytes:0},{expectedStillBytes:'12'},{stillPath:'https://example/a'}]) {
    assert.equal((await invokeImport(s,{stillPath,videoPath,...args})).code,'invalid_argument');
  }
  s.channel.importedSizes.set('occupied',256*1024*1024);
  assert.equal((await invokeImport(s,{stillPath,videoPath})).code,'cache_full');s.channel.importedSizes.clear();
});
test('portable expectations reject missing, truncated and same-size changed files and clean reservations',async s=>{
  const stillPath=path.join(s.root,'source.jpg'),videoPath=path.join(s.root,'movie.mp4');fs.writeFileSync(videoPath,'movie');
  const expectedStillSha256=crypto.createHash('sha256').update(fs.readFileSync(stillPath)).digest('hex');
  const expectedStillBytes=fs.statSync(stillPath).size;
  fs.writeFileSync(stillPath,'SOURCE IMAGE');
  assert.equal(fs.statSync(stillPath).size,expectedStillBytes);
  assert.equal((await invokeImport(s,{stillPath,videoPath,expectedStillSha256,expectedStillBytes})).code,'source_changed');
  fs.writeFileSync(stillPath,'short');
  assert.equal((await invokeImport(s,{stillPath,videoPath,expectedStillBytes})).code,'source_changed');
  fs.unlinkSync(stillPath);
  assert.equal((await invokeImport(s,{stillPath,videoPath,expectedStillSha256})).code,'source_changed');
  assert.equal(s.folderCount(),0);assert.equal(s.channel.importedSizes.size,0);
});
test('portable copy checks expected hashes, bounded streaming and mutations after reading',async s=>{
  const stillPath=path.join(s.root,'source.jpg'),videoPath=path.join(s.root,'movie.mp4');fs.writeFileSync(videoPath,Buffer.alloc(160000,3));
  const expectedVideoSha256=crypto.createHash('sha256').update(fs.readFileSync(videoPath)).digest('hex');
  const good=await invokeImport(s,{stillPath,videoPath,expectedVideoSha256:expectedVideoSha256.toUpperCase(),expectedVideoBytes:160000});
  assert.ok(good.value);s.channel.releaseImportedPair(good.value.get('assetId'));
  let changed=false;s.afterRead=(p,n)=>{if(p===videoPath&&n>0&&!changed){changed=true;fs.appendFileSync(p,'growth');}};
  assert.equal((await invokeImport(s,{stillPath,videoPath})).code,'source_changed');assert.equal(s.folderCount(),0);
});
test('portable import rejects child symlinks including in-root aliases and ambiguous paths',async s=>{
  const stillPath=path.join(s.root,'source.jpg'),videoPath=path.join(s.root,'movie.mp4');fs.writeFileSync(videoPath,'movie');
  fs.symlinkSync(stillPath,path.join(s.root,'alias.jpg'));fs.mkdirSync(path.join(s.root,'real'));fs.symlinkSync(path.join(s.root,'real'),path.join(s.root,'linked'));
  fs.writeFileSync(path.join(s.root,'real','photo.jpg'),'image');
  for(const bad of [s.root+'/alias.jpg',s.root+'/linked/photo.jpg',s.root+'//source.jpg',s.root+'/./source.jpg',s.root+'/../source.jpg',s.root+'-other/source.jpg']) {
    assert.equal((await invokeImport(s,{stillPath:bad,videoPath})).code,'invalid_argument');
  }
  assert.equal(s.folderCount(),0);
});
test('portable import catches parent redirection between validation and source open',async s=>{
  const parent=path.join(s.root,'input');fs.mkdirSync(parent);const stillPath=path.join(parent,'photo.jpg'),videoPath=path.join(s.root,'movie.mp4');
  fs.writeFileSync(stillPath,'image');fs.writeFileSync(videoPath,'movie');
  const outside=fs.mkdtempSync(path.join(os.tmpdir(),'ohos-outside-'));fs.writeFileSync(path.join(outside,'photo.jpg'),'other');
  try {
    s.beforeOpen=(p,mode)=>{if(p===stillPath){s.beforeOpen=undefined;fs.renameSync(parent,parent+'-original');fs.symlinkSync(outside,parent);}};
    assert.equal((await invokeImport(s,{stillPath,videoPath})).code,'source_changed');assert.equal(s.folderCount(),0);
  }finally{fs.rmSync(outside,{recursive:true,force:true});}
});
test('portable import canonicalizes trusted filesDir aliases while rejecting descendant links',async s=>{
  const alias=path.join(s.root,'root-alias');fs.symlinkSync(s.root,alias);s.channel.context.filesDir=alias;
  const videoPath=path.join(s.root,'movie.mp4');fs.writeFileSync(videoPath,'movie');
  const result=await invokeImport(s,{stillPath:alias+'/source.jpg',videoPath});assert.ok(result.value);
  s.channel.releaseImportedPair(result.value.get('assetId'));assert.equal(s.folderCount(),0);
});
test('portable copy rejects truncation and file disappearance during streaming',async s=>{
  const stillPath=path.join(s.root,'source.jpg'),videoPath=path.join(s.root,'movie.mp4');
  for(const mutation of [p=>fs.truncateSync(p,1),p=>fs.unlinkSync(p)]) {
    fs.writeFileSync(videoPath,Buffer.alloc(160000,2));let changed=false;
    s.afterRead=(p,n)=>{if(p===videoPath&&n>0&&!changed){changed=true;mutation(p);}};
    assert.equal((await invokeImport(s,{stillPath,videoPath})).code,'source_changed');
    assert.equal(s.folderCount(),0);assert.equal(s.channel.importedSizes.size,0);
  }
});
test('portable import rejects same-path replacement even when size and content match',async s=>{
  const stillPath=path.join(s.root,'source.jpg'),videoPath=path.join(s.root,'movie.mp4');fs.writeFileSync(videoPath,'movie');
  s.beforeOpen=p=>{if(p===stillPath){s.beforeOpen=undefined;fs.renameSync(p,p+'.old');fs.copyFileSync(p+'.old',p);}};
  assert.equal((await invokeImport(s,{stillPath,videoPath})).code,'source_changed');assert.equal(s.folderCount(),0);
});

(async()=>{let failures=0;for(const [name,body]of tests){const s=setup();try{await body(s);console.log(`PASS ${name}`);}catch(e){failures++;console.error(`FAIL ${name}: ${e.stack}`);}finally{s.cleanup();}}console.log(`${tests.length-failures}/${tests.length} passed`);process.exitCode=failures?1:0;})();
