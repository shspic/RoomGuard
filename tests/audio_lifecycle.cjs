// 仅使用合成 API 替身和合成 PCM，无硬件、真实账号或网络请求。
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {webcrypto, createHash} = require('node:crypto');
const root = path.resolve(__dirname, '..');
const ts = require(path.join(root, 'apps/web/node_modules/typescript'));
const sourcePaths = [
  'services/api/roomguard/audio.py', 'services/api/roomguard/main.py',
  'services/api/roomguard/config.py', 'services/api/roomguard/store.py',
  'services/api/roomguard/models.py', 'services/api/roomguard/schemas.py',
  'apps/web/src/App.tsx', 'apps/web/src/audio/archive.ts',
  'apps/web/src/audio/session.ts', 'apps/web/src/audio/AudioWorkspace.tsx',
  'apps/web/public/audio-worklet.js', 'tools/start_roomguard.ps1',
  'tests/api/test_audio.py', 'tests/browser_audio.js',
];
const hashes = () => Object.fromEntries(sourcePaths.map(file => [file,
  createHash('sha256').update(fs.readFileSync(path.join(root, file))).digest('hex')]));
const before = hashes();
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => {resolve = yes; reject = no;});
  return {promise, resolve, reject};
}
async function until(condition) {
  for (let i = 0; i < 40; i++) {
    if (condition()) return;
    await Promise.resolve();
  }
  throw new Error('合成调度没有到达预期检查点');
}
function load(file, extras = {}, imports = {}) {
  const sandbox = {exports: {}, console, Blob, Response, CompressionStream,
    DecompressionStream, TextEncoder, Uint8Array, ArrayBuffer, DataView,
    crypto: webcrypto, Date, Promise, Error, ...extras,
    require: name => {if (name in imports) return imports[name]; throw new Error('不允许的导入 ' + name);}};
  vm.createContext(sandbox);
  const compiled = ts.transpileModule(fs.readFileSync(path.join(root, file), 'utf8'), {
    compilerOptions: {target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS},
  }).outputText;
  vm.runInContext(compiled, sandbox, {filename: file});
  return {sandbox, exports: sandbox.exports};
}
function sessionHarness(options = {}) {
  const streams = [], archives = [], calls = [], states = [];
  function stream() {
    const track = {stopped: false, onended: null, stop() {this.stopped = true;}};
    const result = {track, getTracks: () => [track], getAudioTracks: () => [track]};
    streams.push(result); return result;
  }
  function node() {return {gain: {value: 0}, connect() {return this;}};}
  class Context {
    constructor() {this.state = 'suspended'; this.destination = node(); this.audioWorklet = {addModule: async () => {}};}
    async resume() {this.state = 'running';}
    async close() {this.state = 'closed';}
    createGain() {return node();}
    createMediaStreamSource() {return node();}
  }
  class Worklet {constructor() {this.port = {onmessage: null, postMessage() {}};} connect() {return this;}}
  class Archive {
    constructor() {archives.push(this);}
    add() {}
    async stop() {this.stopStarted = true; if (this.gate) await this.gate.promise;}
  }
  const media = {implementation: async () => stream(), getUserMedia(options) {calls.push(options); return this.implementation();}};
  const loaded = load('apps/web/src/audio/session.ts', {
    navigator: {mediaDevices: media, storage: {persist: async () => true}},
    AudioContext: options.failContext ? class { constructor() { throw new Error('合成音频设备构造失败'); } } : Context, AudioWorkletNode: Worklet,
    window: {setInterval: () => 1, clearInterval() {}},
  }, {'./archive': {LocalArchive: Archive}});
  const session = new loaded.exports.AudioSession(state => states.push({...state}), () => {});
  return {session, media, stream, streams, archives, calls, states};
}
async function delayedStartAfterStop() {
  const h = sessionHarness(), s = h.session;
  await s.local();
  h.archives[0].gate = deferred();
  const firstStop = s.stop();
  await until(() => h.archives[0].stopStarted);
  const pendingStart = s.local();
  const explicitStop = s.stop('page_left');
  const callsAtStop = h.calls.length;
  h.archives[0].gate.resolve();
  await Promise.all([firstStop, pendingStart, explicitStop]);
  const result = {calls_at_stop: callsAtStop, calls_after_settlement: h.calls.length,
    mode_after_stop: s.state.mode,
    live_synthetic_tracks_after_stop: h.streams.filter(item => !item.track.stopped).length};
  assert.equal(result.calls_at_stop, 1);
  assert.equal(result.calls_after_settlement, 1);
  assert.equal(result.mode_after_stop, 'stopped');
  assert.equal(result.live_synthetic_tracks_after_stop, 0);
  await s.stop();
  return result;
}
async function staleErrorStopsReplacement() {
  const h = sessionHarness(), gate = deferred(), s = h.session;
  h.media.implementation = () => h.calls.length === 1 ? gate.promise : Promise.resolve(h.stream());
  const oldRequest = s.local();
  await until(() => h.calls.length === 1);
  await s.stop();
  await s.local();
  const modeBeforeLateFailure = s.state.mode;
  gate.reject(new Error('合成的旧许可请求拒绝'));
  await oldRequest;
  const result = {mode_before_late_failure: modeBeforeLateFailure,
    mode_after_late_failure: s.state.mode,
    replacement_track_stopped: h.streams[0].track.stopped,
    status_after_late_failure: s.state.status};
  assert.equal(modeBeforeLateFailure, 'local');
  assert.equal(result.mode_after_late_failure, 'local');
  assert.equal(result.replacement_track_stopped, false);
  return result;
}

async function constructorFailureIsHandled() {
 const h=sessionHarness({failContext:true});let rejected=false;
 try {await h.session.local();} catch {rejected=true;}
 assert.equal(rejected,false);assert.equal(h.session.state.mode,'stopped');
 assert.match(h.session.state.error,/合成音频设备构造失败/);assert.equal(h.calls.length,0);
 return {rejected,mode:h.session.state.mode,error:h.session.state.error,microphone_calls:h.calls.length};
}
(async () => {
 const result={at:new Date().toISOString(),synthetic:true,physical_microphone_used:false,
   canceled_start:await delayedStartAfterStop(),stale_error:await staleErrorStopsReplacement(),constructor_failure:await constructorFailureIsHandled()};
 const after=hashes();assert.deepEqual(after,before);
 fs.mkdirSync(path.join(root,'DocuN/evidence/STEP-025'),{recursive:true});
 fs.writeFileSync(path.join(root,'DocuN/evidence/STEP-025/lifecycle-regression-R002.json'),JSON.stringify(result,null,2));
 console.log(JSON.stringify(result));
})().catch(error=>{console.error(error);process.exitCode=1;});
