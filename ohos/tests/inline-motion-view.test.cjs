// Executes production PlatformView and AVPlayer lifetime against SDK adapters.
const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const {test}=require('node:test');
const ts=require('typescript');
const flush=async()=>{for(let n=0;n<8;n++)await new Promise(resolve=>setImmediate(resolve));};
function setup(options={}) {
  const channels=[],actions=[],leases=[],listeners=new Map();let finishCreate,finishRelease,finishPlay;
  const timers = new Set();
  function startTimer(fn,delay) { fn.delay=delay; timers.add(fn); return fn; }
  function expire(elapsed=Infinity) { for(const fn of [...timers]) if(fn.delay<=elapsed) { timers.delete(fn); fn(); } }
  const player={state:'idle',width:options.width ?? 1920,height:options.height ?? 1080,
    on:(name,handler)=>listeners.set(name,handler),off:name=>listeners.delete(name),
    emit(name,value){if(name==='stateChange')this.state=value;listeners.get(name)?.(value);},
    set fdSrc(source){actions.push(['source',source]);if(options.sourceError)throw new Error('source');this.emit('stateChange','initialized');},
    async prepare(){actions.push('prepare');if(options.prepareError)throw new Error('prepare');},
    setVolume:value=>actions.push(['volume',value]),
    play(){actions.push('play');if(options.playError)return Promise.reject(new Error('play'));
      if(options.holdPlay)return new Promise(resolve=>{finishPlay=()=>{player.emit('stateChange','playing');resolve();};});
      this.emit('stateChange','playing');return Promise.resolve();},
    async pause(){actions.push('pause');this.emit('stateChange','paused');},
    release(){actions.push('nativeRelease');if(options.releaseError)return Promise.reject(new Error('release')); if(options.holdRelease)return new Promise(resolve=>{finishRelease=()=>{player.state='released';resolve();};});
      player.state='released';return Promise.resolve();}
  };
  const av={createAVPlayer:()=>{actions.push('create');if(options.createError)return Promise.reject(new Error('create'));
    if(options.holdCreate)return new Promise(resolve=>{finishCreate=()=>resolve(player);});return Promise.resolve(player);},
    VideoScaleType:{VIDEO_SCALE_TYPE_FIT:0}};
  const sdk={PlatformView:class{},PlatformViewFactory:class{},StandardMessageCodec:{INSTANCE:{}},MethodChannel:class{
    constructor(_,name){this.name=name;channels.push(this);}setMethodCallHandler(handler){this.handler=handler;}
    invokeMethod(method,args){actions.push(['event',method,args]);}
  }};
  function load(name) {
    const module={exports:{}};const source=fs.readFileSync('ohos/src/main/ets/media/'+name+'.ets','utf8').split('\n@Builder')[0];
    vm.runInNewContext(ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,{
      module,exports:module.exports,Map,Number,Promise,Math,setTimeout:startTimer,clearTimeout:fn=>timers.delete(fn),XComponentController:class{
        setXComponentSurfaceRect(rect){actions.push(['rect',rect]);}},
      require:id=>id==='@ohos/flutter_ohos'?sdk:id==='@ohos.multimedia.media'?{default:av}:id==='@ohos.file.fs'?{default:{OpenMode:{READ_ONLY:0},open:async()=>({fd:42}),stat:async()=>({size:100}),close:async()=>actions.push('fileClose'),closeSync:file=>actions.push(['draftClose',file.fd])}}:
        id.endsWith('/InlineMotionSession')?load('InlineMotionSession'):{default:{getUriFromPath:p=>'file://'+p}}
    });return module.exports;
  }
  const media={openRecordedReview(...args){if(options.retainError)throw new Error('Draft expired');leases.push(args);return {fd:17};},retainInlinePreview(...args){if(options.retainError)throw new Error('Expired cache');leases.push(args);return ()=>actions.push('leaseRelease');}};
  const factory=new (load('InlineMotionView').InlineMotionFactory)(()=>({}),{},()=>media);
  const args=new Map([['assetId','asset'],['stillPath','/cache/image'],['videoPath','/cache/video'],['format','movingPhoto']]);
  const play=view=>{const results=[];view.onMethodCall({method:'play'},{success:value=>results.push(value.get('played')),error:code=>results.push(code)});return results;};
  const prepared=async view=>{view.controller.onSurfaceCreated('surface-7');await flush();player.emit('stateChange','prepared');await flush();};
  return {factory,args,channels,actions,leases,player,play,prepared,timers,expire,listeners,finishCreate:()=>finishCreate(),finishRelease:()=>finishRelease(),finishPlay:()=>finishPlay()};
}
test('first rendered frame reveals immediately; fit, mute and exact snapshot survive until disposal',async()=>{
  const s=setup(),view=s.factory.create({},7,s.args);assert.deepEqual(s.leases,[['asset','/cache/image','/cache/video','movingPhoto']]);
  assert.equal(s.channels[0].name,'live_photo_kit/inline_motion/7');assert.deepEqual(s.actions,[]);
  const results=s.play(view);view.resize(400,800);await s.prepared(view);
  assert.equal(s.player.surfaceId,'surface-7');assert.equal(s.player.loop,false);assert.ok(s.actions.some(a=>Array.isArray(a)&&a[0]==='volume'&&a[1]===0));
  assert.equal(s.actions.filter(a=>a==='play').length,1);assert.equal(s.actions.filter(a=>Array.isArray(a)&&a[0]==='event').length,0);
  assert.deepEqual(JSON.parse(JSON.stringify(s.actions.filter(a=>Array.isArray(a)&&a[0]==='rect').at(-1)[1])),{offsetX:0,offsetY:0,surfaceWidth:400,surfaceHeight:225});
  s.player.emit('startRenderFrame');s.player.emit('startRenderFrame');assert.deepEqual(s.actions.filter(a=>Array.isArray(a)&&a[0]==='event'),[['event','ready',null]]);
  s.player.emit('timeUpdate',25);s.player.emit('stateChange','completed');assert.deepEqual(results,[true]);assert.equal(s.actions.includes('nativeRelease'),false);
  view.dispose();await flush();assert.deepEqual(s.actions.slice(-3),['nativeRelease','fileClose','leaseRelease']);
});
test('completion without positive progress cannot claim motion success',async()=>{
  const s=setup(),view=s.factory.create({},1,s.args),results=s.play(view);await s.prepared(view);
  s.player.emit('startRenderFrame');s.player.emit('stateChange','completed');assert.deepEqual(results,[false]);view.dispose();await flush();
});
test('disposal waits for pending player creation and release before releasing the cache lease',async()=>{
  const s=setup({holdCreate:true,holdRelease:true}),view=s.factory.create({},1,s.args),results=s.play(view);
  view.controller.onSurfaceCreated('surface');view.dispose();view.dispose();assert.deepEqual(results,[false]);assert.equal(s.channels[0].handler,null);
  s.finishCreate();await flush();assert.deepEqual(s.actions,['create','nativeRelease']);
  s.finishRelease();await flush();assert.deepEqual(s.actions,['create','nativeRelease','leaseRelease']);
});
test('background cancels startup and rejects late ready callbacks',async()=>{
  const s=setup(),view=s.factory.create({},1,s.args),results=s.play(view);view.controller.onSurfaceCreated('surface');await flush();
  s.factory.stopViews();s.player.emit('stateChange','prepared');s.player.emit('startRenderFrame');s.player.emit('timeUpdate',100);
  assert.deepEqual(results,[false]);assert.equal(s.actions.includes('play'),false);assert.equal(s.actions.some(a=>Array.isArray(a)&&a[0]==='event'),false);
  view.dispose();await flush();
});
test('a late play completion after stop is paused and never uncovers the cover',async()=>{
  const s=setup({holdPlay:true}),view=s.factory.create({},1,s.args),results=s.play(view);await s.prepared(view);
  view.stop();s.finishPlay();await flush();s.player.emit('startRenderFrame');assert.deepEqual(results,[false]);assert.equal(s.player.state,'paused');
  assert.equal(s.actions.some(a=>Array.isArray(a)&&a[0]==='event'),false);view.dispose();await flush();
});
test('surface destruction disposes the player and ignores all later callbacks',async()=>{
  const s=setup(),view=s.factory.create({},1,s.args),results=s.play(view);await s.prepared(view);
  view.controller.onSurfaceDestroyed('surface-7');s.player.emit('startRenderFrame');s.player.emit('timeUpdate',10);await flush();
  assert.deepEqual(results,[false]);assert.equal(view.isDisposed(),true);assert.equal(s.actions.filter(a=>a==='leaseRelease').length,1);
});
test('creation, source, preparation and play failures settle pending calls and release once',async()=>{
  for(const key of ['createError','sourceError','prepareError','playError']) {
    const s=setup({[key]:true}),view=s.factory.create({},1,s.args),results=s.play(view);await s.prepared(view);
    assert.deepEqual(results,['preview_failed'],key);view.dispose();await flush();assert.equal(s.actions.filter(a=>a==='leaseRelease').length,1,key);
  }
});
test('invalid snapshot creates an inert channel without allocating a player or lease',async()=>{
  const s=setup({retainError:true}),view=s.factory.create({},8,s.args);assert.deepEqual(s.play(view),['preview_failed']);
  assert.equal(view.videoUri,'');assert.equal(view.stillUri,'');view.dispose();await flush();assert.deepEqual(s.leases,[]);assert.deepEqual(s.actions,[]);
});

test('late released state reaps resources after release rejected, exactly once',async()=>{
  const s=setup({releaseError:true}),view=s.factory.create({},1,s.args);s.play(view);await s.prepared(view);
  view.dispose();await flush();assert.equal(s.actions.includes('fileClose'),false);assert.equal(s.actions.includes('leaseRelease'),false);
  s.player.emit('stateChange','released');s.player.emit('stateChange','released');await flush();
  assert.equal(s.actions.filter(a=>a==='fileClose').length,1);assert.equal(s.actions.filter(a=>a==='leaseRelease').length,1);
});

test('release failure after disposed pending creation still observes the terminal release',async()=>{
  const s=setup({holdCreate:true,releaseError:true}),view=s.factory.create({},1,s.args);s.play(view);
  view.controller.onSurfaceCreated('surface');view.dispose();s.finishCreate();await flush();
  assert.equal(s.actions.includes('leaseRelease'),false);s.player.emit('stateChange','released');await flush();
  assert.equal(s.actions.filter(a=>a==='leaseRelease').length,1);assert.equal(s.actions.includes('fileClose'),false);
});

// Rotated AVPlayer surfaces also rotate their surface offsets. Centering must
// belong to ArkUI's component layout; the decoder's surface origin stays local.
test('rotated portrait and landscape surfaces keep a local origin while layout contains them',async()=>{
  for (const [width,height,expected] of [[360,640,[450,800]],[640,360,[1000,562.5]]]) {
    const s=setup({width,height}),view=s.factory.create({},1,s.args),sizes=[];
    view.setLayoutListener((w,h)=>sizes.push([w,h]));
    view.resize(1000,800);await s.prepared(view);
    assert.deepEqual(sizes.at(-1),expected);
    assert.deepEqual(JSON.parse(JSON.stringify(s.actions.filter(a=>Array.isArray(a)&&a[0]==='rect').at(-1)[1])),
      {offsetX:0,offsetY:0,surfaceWidth:expected[0],surfaceHeight:expected[1]});
    view.resize(400,800);assert.deepEqual(sizes.at(-1),[400,400*height/width]);
    const count=sizes.length;view.resize(NaN,800);view.resize(400,0);assert.equal(sizes.length,count);
    view.dispose();await flush();view.resize(800,800);assert.equal(sizes.length,count);
  }
});
test('layout attached after prepare receives dimensions and detaches without late UI updates',async()=>{
  const s=setup(),view=s.factory.create({},1,s.args),sizes=[];
  await s.prepared(view);view.resize(400,800);
  view.setLayoutListener((w,h)=>sizes.push([w,h]));assert.deepEqual(sizes,[[400,225]]);
  view.setLayoutListener(undefined);view.resize(800,800);assert.equal(sizes.length,1);
  view.dispose();await flush();
});

test('recorded review loops with audio until stop, revealing only a rendered frame',async()=>{
  const s=setup();s.args.set('format','video');s.args.set('recordedReview',true);
  const view=s.factory.create({},17,s.args),result=s.play(view);
  await s.prepared(view);
  assert.deepEqual(s.leases,[['asset','/cache/image','/cache/video']]);
  assert.equal(s.player.loop,true);assert.ok(s.actions.some(a=>Array.isArray(a)&&a[0]==='volume'&&a[1]===1));
  s.player.emit('timeUpdate',300);assert.ok(!s.actions.some(a=>a[0]==='event'));
  s.player.emit('startRenderFrame');s.player.emit('timeUpdate',50);
  assert.equal(s.actions.filter(a=>a[0]==='event'&&a[1]==='ready').length,1);
  assert.deepEqual(result,[]);view.stop();assert.deepEqual(result,[true]);
  view.dispose();await flush();assert.deepEqual(s.actions.slice(-2),['nativeRelease',['draftClose',17]]);
});
test('recorded review requires both its video format and a registered capture',async()=>{
  for(const validFormat of [true,false]) {
    const s=setup({retainError:validFormat});s.args.set('recordedReview',true);
    if(validFormat)s.args.set('format','video');
    const view=s.factory.create({},19,s.args);assert.deepEqual(s.play(view),['preview_failed']);
    view.dispose();await flush();assert.deepEqual(s.leases,[]);
  }
});


test('completion with a hidden cover retries once and waits for actual rendered motion',async()=>{
  const s=setup(),view=s.factory.create({},8,s.args),result=s.play(view);
  await s.prepared(view);
  const staleFrame=s.listeners.get('startRenderFrame'),staleEnd=s.listeners.get('stateChange');
  s.player.emit('timeUpdate',350);
  assert.ok(!s.actions.some(a=>a[0]==='event'),'progress alone cannot reveal the surface');
  s.player.emit('stateChange','completed');await flush();
  assert.deepEqual(result,[]);
  assert.deepEqual(s.actions.filter(a=>typeof a==='string'),['create','prepare','play','nativeRelease','create','prepare']);
  s.player.emit('stateChange','prepared');await flush();
  staleFrame();staleEnd('completed');
  assert.deepEqual(result,[]);assert.ok(!s.actions.some(a=>a[0]==='event'));
  s.player.emit('startRenderFrame');s.player.emit('timeUpdate',100);s.player.emit('stateChange','completed');
  assert.deepEqual(result,[true]);assert.equal(s.timers.size,0);
  assert.equal(s.actions.filter(a=>a[0]==='event'&&a[1]==='ready').length,1);
  view.dispose();await flush();
  assert.equal(s.actions.filter(a=>a==='fileClose').length,1);
  assert.equal(s.actions.filter(a=>a==='leaseRelease').length,1);
});

test('first frame watchdog is bounded and never overlaps decoders',async()=>{
  const s=setup({holdRelease:true}),view=s.factory.create({},9,s.args),result=s.play(view);
  await s.prepared(view);
  s.expire();await flush();assert.equal(s.actions.filter(a=>a==='create').length,1);
  s.player.emit('startRenderFrame');assert.ok(!s.actions.some(a=>a[0]==='event'));
  s.finishRelease();await flush();
  s.player.emit('stateChange','prepared');await flush();
  assert.equal(s.actions.filter(a=>a==='play').length,2);
  s.player.emit('timeUpdate',200);s.expire();await flush();
  assert.deepEqual(result,['preview_failed']);assert.equal(s.timers.size,0);
  s.player.emit('startRenderFrame');s.player.emit('stateChange','completed');s.expire();
  assert.deepEqual(result,['preview_failed']);assert.ok(!s.actions.some(a=>a[0]==='event'));
  view.dispose();await flush();s.finishRelease();await flush();
});

test('missing surface times out without restarting and duplicate play cannot extend deadline',async()=>{
  const s=setup(),view=s.factory.create({},10,s.args),result=s.play(view);
  assert.equal(s.timers.size,1);const token=[...s.timers][0];
  assert.deepEqual(s.play(view),['busy']);assert.ok(s.timers.has(token));
  s.expire();assert.deepEqual(result,['preview_failed']);
  view.dispose();await flush();assert.deepEqual(s.actions,['leaseRelease']);
});

test('stopping or disposing with recovery in flight cannot resurrect a preview',async()=>{
  for(const stop of ['stop','dispose']){
    const s=setup({holdRelease:true}),view=s.factory.create({},11,s.args),result=s.play(view);
    await s.prepared(view);s.expire();await flush();
    view[stop]();assert.deepEqual(result,[false]);assert.equal(s.timers.size,0);
    s.finishRelease();await flush();view.dispose();await flush();
    assert.equal(s.actions.filter(a=>a==='create').length,1);
    assert.deepEqual(s.actions.slice(-3),['nativeRelease','fileClose','leaseRelease']);
  }
});

test('recorded review retains the existing external startup watchdog',async()=>{
  const s=setup();s.args.set('format','video');s.args.set('recordedReview',true);
  const view=s.factory.create({},12,s.args);s.play(view);await s.prepared(view);
  assert.equal(s.timers.size,0);view.dispose();await flush();
});

test('slow preparation gets its own deadline before the first-frame timer starts',async()=>{
  const s=setup(),view=s.factory.create({},17,s.args),result=s.play(view);
  view.controller.onSurfaceCreated('surface-7');await flush();
  const preparation=[...s.timers][0];
  s.expire(4100);
  assert.deepEqual(result,[]);assert.equal(s.actions.includes('play'),false);
  s.player.emit('stateChange','prepared');await flush();
  assert.equal(s.actions.filter(a=>a==='play').length,1);
  assert.equal(s.timers.has(preparation),false);
  assert.equal([...s.timers][0].delay,4000);
  s.player.emit('startRenderFrame');s.player.emit('timeUpdate',740);
  s.player.emit('stateChange','completed');
  assert.deepEqual(result,[true]);assert.equal(s.timers.size,0);
  view.dispose();await flush();
});

test('a first frame without further progress cannot hang, and a repeated position does not reset its timeout',async()=>{
  for (const started of [false,true]) {
    const s=setup(),view=s.factory.create({},18,s.args),result=s.play(view);
    await s.prepared(view);s.player.emit('startRenderFrame');
    const deadline=[...s.timers][0];assert.ok(deadline);
    if(started){
      s.player.emit('timeUpdate',500);
      assert.ok(!s.timers.has(deadline));
      const progressed=[...s.timers][0];
      s.player.emit('timeUpdate',500);assert.ok(s.timers.has(progressed));
    }
    s.expire();s.player.emit('stateChange','completed');
    assert.deepEqual(result,['preview_failed']);assert.equal(s.timers.size,0);
    assert.equal(s.actions.filter(a=>a==='create').length,1);
    view.dispose();await flush();
  }
});
