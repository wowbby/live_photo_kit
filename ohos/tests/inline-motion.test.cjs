// Production playback state, independent of ArkUI rendering and private media.
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');
const ts = require('typescript');
function setup() {
  const module={exports:{}};
  const source=fs.existsSync('ohos/src/main/ets/media/InlineMotionSession.ets') ? fs.readFileSync('ohos/src/main/ets/media/InlineMotionSession.ets','utf8') : '';
  vm.runInNewContext(ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText,{module,exports:module.exports,Map,Number,require:()=>({})});
  const actions=[],results=[],ready=[];
  const session=module.exports.InlineMotionSession ? new module.exports.InlineMotionSession(()=>actions.push('restart'),()=>actions.push('pause'),()=>ready.push('ready')) : null;
  const result=()=>({success:v=>results.push(v.get('played')),error:code=>results.push(code)});
  return {session,actions,results,ready,result};
}
test('creation never plays; play waits for prepared then restarts, progress and rendering prove playback',()=>{
  const s=setup();assert.ok(s.session,'inline playback state must exist');assert.deepEqual(s.actions,[]);
  s.session.play(s.result());assert.deepEqual(s.actions,[]);s.session.prepared();assert.deepEqual(s.actions,['restart']);
  s.session.update(0);s.session.finish();assert.deepEqual(s.results,[false]);
  s.session.play(s.result());s.session.rendered();s.session.update(0.1);s.session.finish();assert.deepEqual(s.results,[false,true]);
});
test('stop, background/dispose cancellation resolves pending without accepting late callbacks',()=>{
  const s=setup();assert.ok(s.session);s.session.play(s.result());s.session.stop();s.session.prepared();s.session.update(1);s.session.finish();
  assert.deepEqual(s.results,[false]);assert.deepEqual(s.actions,['pause']);
  s.session.play(s.result());s.session.rendered();s.session.update(1);s.session.dispose();assert.deepEqual(s.results,[false,true]);
  s.session.play(s.result());assert.equal(s.results[2],'preview_closed');
});
test('duplicate play is busy and native playback failure rejects the original call',()=>{
  const s=setup();assert.ok(s.session);s.session.play(s.result());s.session.play(s.result());assert.deepEqual(s.results,['busy']);
  s.session.failed();assert.deepEqual(s.results,['busy','preview_failed']);s.session.prepared();assert.deepEqual(s.actions,['pause']);
  s.session.play(s.result());assert.equal(s.results[2],'preview_failed');
});
test('first rendered frame reveals immediately without waiting for a progress tick',()=>{
  const s=setup();s.session.play(s.result());s.session.prepared();
  assert.deepEqual(s.ready,[],'prepared must not reveal a blank native surface');
  s.session.update(0);s.session.update(NaN);s.session.update(-1);assert.deepEqual(s.ready,[]);
  s.session.rendered();s.session.rendered();assert.deepEqual(s.ready,['ready']);
  s.session.finish();assert.deepEqual(s.results,[false],'one rendered still frame is not proof of dynamic playback');
  s.session.rendered();assert.deepEqual(s.ready,['ready']);
  s.session.play(s.result());s.session.rendered();s.session.update(0.02);s.session.finish();
  assert.deepEqual(s.ready,['ready','ready']);assert.deepEqual(s.results,[false,true]);
});
test('late progress after cancellation or failure cannot uncover the static cover',()=>{
  for (const stop of ['stop','failed','dispose']) {
    const s=setup();s.session.play(s.result());s.session.prepared();s.session[stop]();s.session.update(1);
    s.session.rendered();
    assert.deepEqual(s.ready,[],stop);
  }
});

test('timestamps behind an unrevealed cover cannot count as visible motion',()=>{
  const s=setup();s.session.play(s.result());s.session.prepared();
  s.session.update(0.3);s.session.update(1.0);s.session.finish();
  assert.deepEqual(s.results,[false]);assert.deepEqual(s.ready,[]);
});
