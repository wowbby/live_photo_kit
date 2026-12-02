// Exercise production plugin lifecycle against SDK-shaped adapters without media access.
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const { test } = require('node:test');
const ts = require('typescript');
function setup() {
  const channels = [], factories = [], callbacks = new Map(), emitted = [], removed = [];
  let nextId = 0;
  const application = {
    on(type, callback) { assert.equal(type, 'abilityLifecycle'); callbacks.set(++nextId, callback); return nextId; },
    off(type, id) { removed.push(id); callbacks.delete(id); return Promise.resolve(); }
  };
  const ability = () => ({context: { getApplicationContext: () => application, eventHub: { emit: name => emitted.push(name) } }});
  const module = {exports:{}};
  const source = fs.readFileSync('ohos/src/main/ets/LivePhotoKitPlugin.ets', 'utf8');
  vm.runInNewContext(ts.transpileModule(source, {compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText, {
    module, exports:module.exports,
    require(id) {
      if(id.endsWith('/MediaChannel')) return {MediaChannel: class {
        constructor(context, messenger) { this.context=context;this.messenger=messenger;this.disposals=0;channels.push(this); }
        dispose() { this.disposals++; }
        authorizePickedUri(uri) { this.uri=uri; }
      }};
      if(id.endsWith('/InlineMotionView')) return {InlineMotionFactory: class {
        constructor(context, messenger, media) { this.context=context;this.media=media;this.disposals=0;this.stops=0; }
        disposeViews() { this.disposals++; }
        stopViews() { this.stops++; }
      }};
      if(id.endsWith('/EmbeddedPhotoPicker')) return {EmbeddedPhotoPickerFactory: class {
        constructor(context, messenger, authorize) { this.context=context;this.authorize=authorize;this.disposals=0;factories.push(this); }
        disposeViews() { this.disposals++; }
      }};
      return {};
    }
  });
  const plugin = new module.exports.default();
  const registrations = [], messenger = {};
  const engine = {getBinaryMessenger:()=>messenger,getPlatformViewRegistry:()=>({registerViewFactory:(name, factory)=>registrations.push([name,factory])})};
  return {plugin,engine,ability,callbacks,channels,factories,emitted,removed,registrations,messenger};
}
test('registers one factory per engine; reattachment switches context and unregisters old lifecycle callback', () => {
  const s=setup();s.plugin.onAttachedToEngine(s.engine);
  const first=s.ability(), second=s.ability();
  assert.throws(()=>s.factories[0].context());
  s.plugin.onAttachedToAbility({getAbility:()=>first});
  const callback=s.callbacks.get(1);
  callback.onAbilityBackground(second);assert.deepEqual(s.emitted,[]);
  callback.onAbilityBackground(first);callback.onAbilityForeground(first);
  assert.deepEqual(s.emitted,['livePhotoBackground','livePhotoForeground']);
  s.factories[0].authorize('file://media/Photo/1');assert.equal(s.channels[0].uri,'file://media/Photo/1');
  s.plugin.onAttachedToAbility({getAbility:()=>second});
  assert.equal(s.channels[0].disposals,1);assert.deepEqual(s.removed,[1]);
  assert.equal(s.factories[0].context(),second.context);assert.equal(s.registrations.length,2);
  assert.equal(s.callbacks.size,1);
  callback.onAbilityBackground(first);assert.equal(s.emitted.length,2);
  s.plugin.onDetachedFromEngine(s.engine);
  assert.equal(s.channels[1].disposals,1);assert.equal(s.callbacks.size,0);
  assert.throws(()=>s.factories[0].context());assert.throws(()=>s.factories[0].authorize('uri'));
  s.plugin.onDetachedFromAbility();assert.equal(s.channels[1].disposals,1);
});
test('ability destruction disposes channel and picker callbacks before a later engine detach', () => {
  const s=setup();s.plugin.onAttachedToEngine(s.engine);const ability=s.ability();
  s.plugin.onAttachedToAbility({getAbility:()=>ability});const before=s.factories[0].disposals;
  s.callbacks.get(1).onAbilityDestroy(ability);
  assert.equal(s.channels[0].disposals,1);assert.equal(s.factories[0].disposals,before+1);
  assert.equal(s.callbacks.size,0);s.plugin.onDetachedFromEngine(s.engine);
  assert.equal(s.channels[0].disposals,1);
});

test('inline views stop only for their ability and release before media disposal',()=>{
  const s=setup();s.plugin.onAttachedToEngine(s.engine);
  const registration=s.registrations.find(([name])=>name==='live_photo_kit/inline_motion');assert.ok(registration);
  const factory=registration[1],ability=s.ability();s.plugin.onAttachedToAbility({getAbility:()=>ability});
  assert.equal(factory.media(),s.channels[0]);
  const callback=s.callbacks.get(1);callback.onAbilityBackground(s.ability());assert.equal(factory.stops,0);
  callback.onAbilityBackground(ability);assert.equal(factory.stops,1);
  const before=factory.disposals;s.plugin.onDetachedFromAbility();assert.equal(factory.disposals,before+1);
  assert.throws(()=>factory.media());
});
