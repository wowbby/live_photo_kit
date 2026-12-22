const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');
const ts = require('typescript');

const code = ts.transpileModule(fs.readFileSync('ohos/src/main/ets/media/PhotoWallLibrary.ets', 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
}).outputText;

function library() {
  const state = { granted: false, declared: true, grantOnRequest: false, prompts: 0, reads: 0, opened: 0, closed: 0, releases: 0, pixelReleases: 0, packerReleases: 0 };
  const context = { applicationInfo: { accessTokenId: 7 } };
  class Predicates {
    constructor() { this.matches = {}; this.sort = []; }
    equalTo(k,v) { this.matches[k] = v; return this; }
    in(k,v) { this.matches[k] = v; return this; }
    orderByDesc(k) { this.sort.push(k); return this; }
    limit(n,o) { this.n=n; this.o=o; return this; }
  }
  function fetch(list) {
    state.opened++;
    return { getAllObjects: async () => list, getCount: () => list.length,
      getRangeObjects: async (offset,count) => list.slice(offset,offset+count),
      getObjectByPosition: async i => list[i],
      getFirstObject: async () => list[0], close: () => state.closed++ };
  }
  const moving = { uri: 'file://media/Photo/7/photo.jpg', photoType: 1, get: () => 3,
    getThumbnail: async size => { state.pixelSize = size; return {release: async () => state.pixelReleases++}; } };
  const still = { ...moving, uri: 'file://media/Photo/8/photo.jpg', get: () => 0 };
  const video = { ...moving, uri: 'file://media/Photo/9/video.mp4', photoType: 2, get:key=>key==='duration'?3254:0 };
  const photos = [moving, still, video];
  const getAssets = async ({predicates:p,fetchColumns}) => {
    state.columns = fetchColumns;
    state.query = p;
    let list = p.matches.uri ? photos.filter(x => x.uri === p.matches.uri) : photos.filter(x => Array.isArray(p.matches.type)
      ? p.matches.type.includes(x.photoType) : x.photoType === p.matches.type);
    if (p.n !== undefined) list = list.slice(p.o, p.o+p.n);
    return fetch(list);
  };
  const album = {albumUri:'file://media/PhotoAlbum/42', albumName:'相册', count:3, imageCount:2, videoCount:1, getAssets};
  const photo = { PhotoKeys: {URI:'uri', DURATION:'duration', PHOTO_TYPE:'type', PHOTO_SUBTYPE:'subtype', DATE_ADDED:'added', DATE_TAKEN:'taken', DISPLAY_NAME:'name'},
    PhotoType: {IMAGE:1, VIDEO:2}, AlbumType: {USER:0,SYSTEM:1,SOURCE:2}, AlbumSubtype: {FAVORITE:1,ANY:-1}, AlbumKeys:{URI:'uri'},
    PhotoSubtype:{MOVING_PHOTO:3}, getPhotoAccessHelper: () => { state.reads++; return {
      getAssets, getAlbums: async (type,_,opts) => fetch(type===0 && (!opts || opts.predicates.matches.uri===album.albumUri) ? [album] : []),
      release: async () => state.releases++ }; } };
  const modules = {
    '@ohos.abilityAccessCtrl': {GrantStatus:{PERMISSION_GRANTED:0}, createAtManager: () => ({
      checkAccessTokenSync: () => state.granted ? 0 : -1,
      requestPermissionsFromUser: async () => { state.prompts++; state.granted=state.grantOnRequest; }
    })},
    '@ohos.bundle.bundleManager': {BundleFlag:{GET_BUNDLE_INFO_WITH_REQUESTED_PERMISSION:16},
      getBundleInfoForSelf: async () => ({reqPermissionDetails:state.declared ? [{name:'ohos.permission.READ_IMAGEVIDEO'}] : []})},
    '@ohos.deviceInfo': {sdkApiVersion:26}, '@ohos.file.photoAccessHelper':photo,
    '@ohos.data.dataSharePredicates':{DataSharePredicates:Predicates},
    '@ohos.multimedia.image':{createImagePacker:()=>({packToData:async () => new Uint8Array([255,216,255,217]).buffer,release:async()=>state.packerReleases++})}
  };
  const api = {};
  vm.runInNewContext(code, { exports:api, Uint8Array, require: name => ({default:modules[name]}) });
  return {photos,state, permission:request=>api.wallAlbumPermission(context,request), bridge:new api.PhotoWallLibrary(context), moving, still, video, album};
}

test('permission is requested only by the current action and only when the host declared it', async () => {
  const {state, permission, bridge} = library();
  assert.equal(await permission(false),false);
  await assert.rejects(bridge.albums(), {code:201});
  state.declared=false;
  assert.equal(await permission(true),false);
  assert.equal(state.prompts,0);
  state.declared=true;
  assert.equal(await permission(true),false);
  state.grantOnRequest=true;
  assert.equal(await permission(true),true);
  assert.equal(await permission(true),true);
  assert.equal(state.prompts,2);
  assert.equal(state.reads,0);
});

test('pages use bounded date-ordered image queries and identify both moving and still photos', async () => {
  const {state, bridge, album, moving, still} = library(); state.granted=true;
  const albums=await bridge.albums();
  assert.equal(albums[0].get('id'),album.albumUri); assert.equal(albums[0].get('name'),'相册');
  const first=await bridge.page('',0,1);
  assert.equal(first[0].get('id'),moving.uri);
  assert.equal(first[0].get('moving'),true);
  assert.deepEqual(state.query.sort,['added','taken','name']);
  const next=await bridge.page(album.albumUri,1,1);
  assert.equal(next[0].get('id'),still.uri); assert.equal(next[0].get('moving'),false);
  assert.equal((await bridge.page('',2,10)).length,0);
  await assert.rejects(bridge.page('',0,1000));
  await assert.rejects(bridge.page('stale',0,1));
  assert.equal(state.opened,state.closed);
  assert.equal(state.reads,state.releases);
});

test('thumbnails use a sized PixelMap and recheck grants before access', async () => {
  const {state, bridge, moving, video} = library(); state.granted=true;
  assert.equal(await bridge.isReadable(video.uri),false);
  assert.equal(await bridge.isReadable(moving.uri),true);
  assert.deepEqual(Array.from(await bridge.thumbnail(moving.uri,192)),[255,216,255,217]);
  assert.equal(state.pixelSize.width,192); assert.equal(state.pixelReleases,1); assert.equal(state.packerReleases,1);
  await assert.rejects(bridge.thumbnail('file://outside',192));
  await assert.rejects(bridge.thumbnail(moving.uri,1000));
  state.granted=false;
  await assert.rejects(bridge.thumbnail(moving.uri,192), {code:201});
  assert.equal(state.opened,state.closed); assert.equal(state.reads,state.releases);
});

test('one result set keeps adjacent pages stable when a newer photo arrives between reads', async () => {
  const {state, bridge, photos, moving, still} = library(); state.granted=true;
  const first=await bridge.page('',0,1);
  photos.unshift({...moving,uri:'file://media/Photo/10/new.jpg'});
  assert.equal(first[0].get('id'),moving.uri);
  assert.equal((await bridge.page('',1,1))[0].get('id'),still.uri);
  assert.equal(state.reads,1);
  await bridge.close();
  assert.equal(state.opened,state.closed); assert.equal(state.reads,state.releases);
});

test('mixed and video pages include duration and never reuse an image-only cursor', async () => {
  const {state,bridge,album,moving,still,video}=library();
  await assert.rejects(bridge.page('',0,1,'photoAndVideo'),{code:201});
  assert.equal(state.prompts,0);
  state.granted=true;
  const legacy=await bridge.page('',0,2);
  assert.deepEqual([...legacy[0].keys()],['id','moving']);
  assert.deepEqual([...state.columns],['subtype']);
  const more=await bridge.page('',2,3,'photoAndVideo');
  assert.equal(more[0].get('id'),video.uri);
  assert.equal(more[0].get('durationMs'),3254);
  assert.deepEqual([...state.columns],['subtype','duration']);
  await bridge.albums('photoAndVideo');
  const mixed=await bridge.page(album.albumUri,0,8,'photoAndVideo');
  assert.deepEqual(Array.from(mixed,r=>[r.get('id'),r.get('moving'),r.get('video')]),
    [[moving.uri,true,false],[still.uri,false,false],[video.uri,false,true]]);
  const videos=await bridge.page('',0,2,'videoOnly');
  assert.equal(videos.length,1);
  assert.equal(videos[0].get('id'),video.uri);
  assert.equal(state.opened,state.closed);
  assert.equal(state.releases,state.reads);
});

test('album type and authorization narrow thumbnail and selection access, without prompting',async () => {
  const {state,bridge,album,still,video}=library();
  state.granted=true;
  album.imageCount=0;
  assert.equal((await bridge.albums()).length,0);
  assert.equal((await bridge.albums('videoOnly')).length,1);
  album.videoCount=0;
  assert.equal((await bridge.albums('videoOnly')).length,0);
  assert.equal((await bridge.albums('photoAndVideo')).length,1);
  assert.equal(await bridge.isReadable(video.uri),false);
  assert.equal(await bridge.isReadable(video.uri,'photoAndVideo'),true);
  assert.equal(await bridge.isReadable(still.uri,'videoOnly'),false);
  await assert.rejects(bridge.thumbnail(video.uri,192));
  assert.equal((await bridge.thumbnail(video.uri,192,'videoOnly')).length,4);
  await assert.rejects(bridge.isReadable(video.uri,'unexpected'));
  await assert.rejects(bridge.page('',0,1,'unexpected'));
  state.granted=false;
  await assert.rejects(bridge.thumbnail(video.uri,192,'photoAndVideo'),{code:201});
  assert.equal(state.prompts,0);
  assert.equal(state.releases,state.reads);
});
