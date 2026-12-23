const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require('typescript');

const root = path.resolve(__dirname, '../../ohos/entry/src/main/ets');
const options = {
  enable: true, ipv6: false, mtu: 1500, congestionController: '',
  routes: ['0.0.0.0/0'],
  accessControlProps: { enable: false, mode: 'rejectSelected', acceptList: [], rejectList: [] },
};

function platformBoundary() {
  const events = [];
  const timers = new Map();
  const cache = new Map();
  let timerId = 0;
  const native = {
    connectVpnHost() { return 9; },
    sendVpnStatus(...args) { events.push(['status', ...args]); return true; },
    closeVpnConnection(id) { events.push(['close', id]); },
  };
  const connection = {
    async create() { return 11; },
    async destroy() { events.push(['destroy']); },
  };
  const vpn = {
    async startVpnExtensionAbility() {},
    async stopVpnExtensionAbility() {},
    createVpnConnection() { return connection; },
  };
  const host = {
    bundleName: 'com.adaway.clash', filesDir: '/sandbox',
    log() {}, startBackgroundTask() {}, stopBackgroundTask() {},
    bindVpnExtension() {}, unbindVpnExtension() {},
  };
  const mocks = {
    '@ohos.net.vpnExtension': vpn,
    '@ohos.app.ability.VpnExtensionAbility': class {
      constructor() { this.context = { applicationInfo: { name: host.bundleName } }; }
    },
    '@kit.CoreFileKit': { fileIo: {} },
    '@ohos.rpc': { RemoteObject: class {} },
    '@ohos.data.preferences': {},
  };
  function load(filename) {
    filename = path.resolve(filename);
    if (cache.has(filename)) return cache.get(filename).exports;
    const module = { exports: {} };
    cache.set(filename, module);
    const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
      fileName: filename.replace(/\.ets$/, '.ts'),
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021, esModuleInterop: true },
      reportDiagnostics: true,
    });
    assert.deepEqual(output.diagnostics, [], filename);
    function requireModule(name) {
      if (Object.hasOwn(mocks, name)) return mocks[name];
      if (name === './service_rpc' || name.endsWith('/service_rpc')) return { nativeBridge: native };
      assert.ok(name.startsWith('.'), `unmocked platform module ${name}`);
      const base = path.resolve(path.dirname(filename), name);
      const resolved = [base, `${base}.ts`, `${base}.ets`].find(file => fs.existsSync(file));
      assert.ok(resolved, name);
      return load(resolved);
    }
    const script = new vm.Script(`(function(require,module,exports,loadNativeModule,setTimeout,clearTimeout,setInterval,clearInterval,console){${output.outputText}\n})`, { filename });
    const setTimer = callback => { const id = ++timerId; timers.set(id, callback); return id; };
    script.runInThisContext()(requireModule, module, module.exports, () => native,
      setTimer, id => timers.delete(id), setTimer, id => timers.delete(id),
      { info() {}, warn() {}, error() {} });
    return module.exports;
  }
  return {
    events, timers, vpn, connection, load,
    machine: () => new (load(`${root}/plugins/service_machine.ets`).ServiceController)(host, {}),
    ability: () => new (load(`${root}/vpn/FlClashVpnAbility.ets`).default)(),
  };
}

for (const code of [201, 16000011, 401]) {
  test(`platform Error ${code}: start boundary retains identity, code and message`, async () => {
    const h = platformBoundary();
    const error = Object.assign(new Error(`start failed ${code}`), { code });
    h.vpn.startVpnExtensionAbility = async () => { throw error; };
    const machine = h.machine();
    await assert.rejects(machine.startVpnExtension(options), actual => actual === error && actual.code === code && actual.message === error.message);
    assert.equal(machine.extensionStarted, false);
  });

  for (const type of ['failed', 'status']) {
    test(`platform Error ${code}: ability cleanup and ${type} transport preserve code/message`, async () => {
      const h = platformBoundary();
      const error = Object.assign(new Error(`connection failed ${code}`), { code, secret: 'not-on-wire' });
      h.connection.create = async () => { throw error; };
      const ability = h.ability();
      await assert.rejects(ability.onCreate({ parameters: {
        socketPath: '/sandbox/vpn.sock', optionsJson: JSON.stringify(options),
      } }), actual => actual === error);
      const message = h.events.find(event => event[0] === 'status')[3];
      assert.deepEqual(JSON.parse(message), { vpnFailure: true, code, message: error.message });
      assert.equal(h.events.filter(event => event[0] === 'destroy').length, 1);
      assert.equal(h.events.filter(event => event[0] === 'close').length, 1);
      await ability.onDestroy();
      assert.equal(h.events.filter(event => event[0] === 'destroy').length, 1);
      assert.equal(h.events.filter(event => event[0] === 'close').length, 1);
      const machine = h.machine();
      const pending = machine.startVpnTunnel(options, () => true);
      machine.onVpnEvent(JSON.stringify({ type, state: 'failed', message }));
      await assert.rejects(pending, actual => actual instanceof Error && actual !== error && actual.code === code && actual.message === error.message);
      assert.equal(machine.lastStartFailure === 'vpn_permission', code === 201);
      assert.equal(machine.pendingTun, null);
      assert.equal(h.timers.size, 0);
    });
  }
}

test('platform synchronous Error: preserve identity and close host once without a connection', async () => {
  const h = platformBoundary();
  const error = Object.assign(new Error('invalid connection'), { code: 401 });
  h.vpn.createVpnConnection = () => { throw error; };
  const ability = h.ability();
  await assert.rejects(ability.onCreate({ parameters: {
    socketPath: '/sandbox/vpn.sock', optionsJson: JSON.stringify(options),
  } }), actual => actual === error);
  assert.deepEqual(JSON.parse(h.events.find(event => event[0] === 'status')[3]), {
    vpnFailure: true, code: 401, message: error.message,
  });
  await ability.onDestroy();
  assert.equal(h.events.filter(event => event[0] === 'destroy').length, 0);
  assert.equal(h.events.filter(event => event[0] === 'close').length, 1);
});

test('normalization of non-Error values preserves fields, not object identity', () => {
  const h = platformBoundary();
  const { asRethrowable } = h.load(`${root}/plugins/vpn_error.ts`);
  for (const code of [201, 16000011, 401]) {
    const value = { code, message: `boundary value ${code}` };
    const normalized = asRethrowable(value);
    assert.ok(normalized instanceof Error);
    assert.notEqual(normalized, value);
    assert.equal(normalized.code, code);
    assert.equal(normalized.message, value.message);
    assert.equal(asRethrowable(normalized), normalized);
  }
});
