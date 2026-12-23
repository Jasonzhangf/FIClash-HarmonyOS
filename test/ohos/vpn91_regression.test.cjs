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

function harness(bundleName) {
  const events = [];
  const cache = new Map();
  let nextTimer = 1;
  const timers = new Map();
  const context = {
    applicationInfo: { name: bundleName },
    abilityInfo: { bundleName },
    connectServiceExtensionAbility(want) { events.push(['bind', want]); return 7; },
    async disconnectServiceExtensionAbility(id) { events.push(['unbind', id]); },
  };
  const native = {
    connectVpnHost() { return 9; },
    sendTunFd() { return true; },
    sendVpnStatus(...args) { events.push(['status', ...args]); return true; },
    async waitProtectRequest() { return '{"closed":true}'; },
    closeVpnConnection(id) { events.push(['closeConnection', id]); },
    closeFd(id) { events.push(['closeFd', id]); },
    setPlatformHost(value) { events.push(['platformHost', value]); return true; },
  };
  const connection = {
    async create(config) { events.push(['create', config]); return 11; },
    async protectProcessNet() {},
    async destroy() { events.push(['destroy']); },
  };
  const vpn = {
    async startVpnExtensionAbility(want) { events.push(['start', want]); },
    async stopVpnExtensionAbility(want) { events.push(['stop', want]); },
    createVpnConnection() { return connection; },
  };
  const rpc = { async call(method) { events.push(['rpc', method]); } };
  const host = {
    bundleName, filesDir: '/sandbox', sdkInt: 24,
    log(message) { events.push(['log', message]); },
    startBackgroundTask() { events.push(['backgroundStart']); },
    stopBackgroundTask() { events.push(['backgroundStop']); },
    bindVpnExtension() { events.push(['hostBind']); },
    unbindVpnExtension() { events.push(['hostUnbind']); },
    endRunUsage() { events.push(['usageEnd']); },
  };
  const mocks = {
    '@ohos.net.vpnExtension': vpn,
    '@ohos.app.ability.VpnExtensionAbility': class { constructor() { this.context = context; } },
    '@ohos.app.ability.wantAgent': {
      OperationType: { START_ABILITY: 1 },
      async getWantAgent(info) { events.push(['agent', info]); return {}; },
    },
    '@ohos.resourceschedule.backgroundTaskManager': {
      async startBackgroundRunning() { return { notificationId: 1 }; },
      async stopBackgroundRunning() { events.push(['backgroundStop']); },
    },
    '@kit.NotificationKit': { notificationManager: {
      SlotType: { LIVE_VIEW: 1 }, ContentType: { NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW: 1 },
      async publish() {},
    } },
    '@kit.CoreFileKit': { fileIo: {} },
    '@ohos.rpc': { RemoteObject: class {} },
    '@ohos.data.preferences': {},
  };
  function load(filename) {
    filename = path.resolve(filename);
    if (cache.has(filename)) return cache.get(filename).exports;
    const module = { exports: {} };
    cache.set(filename, module);
    if (filename.endsWith('.ts') && process.env.VPN91_COMPILED_DIR) {
      const compiled = path.join(process.env.VPN91_COMPILED_DIR, path.relative(root, filename).replace(/\.ts$/, '.js'));
      module.exports = require(compiled);
      return module.exports;
    }
    const source = fs.readFileSync(filename, 'utf8');
    const output = ts.transpileModule(source, {
      fileName: filename.replace(/\.ets$/, '.ts'),
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021, esModuleInterop: true },
      reportDiagnostics: true,
    });
    assert.deepEqual(output.diagnostics, [], `transpile diagnostics: ${filename}`);
    function requireModule(name) {
      if (Object.hasOwn(mocks, name)) return mocks[name];
      if (name.endsWith('/service_rpc') || name === './service_rpc') {
        return { nativeBridge: native, ServiceRpc: class {} };
      }
      if (name === './usage_spool') return { UsageSpool: class {} };
      assert.ok(name.startsWith('.'), `unmocked platform module ${name}`);
      const base = path.resolve(path.dirname(filename), name);
      const resolved = [base, `${base}.ts`, `${base}.ets`].find(file => fs.existsSync(file));
      assert.ok(resolved, `missing module ${name}`);
      return load(resolved);
    }
    const script = new vm.Script(`(function(require,module,exports,loadNativeModule,setTimeout,clearTimeout,setInterval,clearInterval,console){${output.outputText}\n})`, { filename });
    const setTimer = callback => { const id = nextTimer++; timers.set(id, callback); return id; };
    script.runInThisContext()(requireModule, module, module.exports, () => native,
      setTimer, id => timers.delete(id), setTimer, id => timers.delete(id),
      { info() {}, warn() {}, error() {} });
    return module.exports;
  }
  return { events, timers, context, host, rpc, vpn, native, connection, load,
    machine: () => new (load(`${root}/plugins/service_machine.ets`).ServiceController)(host, rpc),
    ability: () => new (load(`${root}/vpn/FlClashVpnAbility.ets`).default)(),
    runtime: () => load(`${root}/plugins/service_runtime.ets`).serviceRuntime,
  };
}

for (const bundle of ['com.follow.clash', 'com.adaway.clash']) {
  test(`${bundle}: start and stop Wants use running identity and preserve parameters`, async () => {
    const h = harness(bundle);
    const machine = h.machine();
    await machine.startVpnExtension(options);
    assert.deepEqual(h.events.find(e => e[0] === 'start')[1], {
      bundleName: bundle, abilityName: 'FlClashVpnAbility',
      parameters: { socketPath: '/sandbox/flclash-vpn.sock', optionsJson: JSON.stringify(options) },
    });
    assert.deepEqual(h.events.map(e => e[0]), ['start', 'backgroundStart', 'hostBind']);
    await machine.stopVpnExtension();
    assert.deepEqual(h.events.find(e => e[0] === 'stop')[1], { bundleName: bundle, abilityName: 'FlClashVpnAbility' });
    assert.deepEqual(h.events.slice(-3).map(e => e[0]), ['hostUnbind', 'backgroundStop', 'stop']);
  });

  test(`${bundle}: binding and keepalive target runtime context identity`, async () => {
    const h = harness(bundle);
    const runtime = h.runtime();
    runtime.setAbilityContext(h.context);
    runtime.bindVpnExtension();
    assert.deepEqual(h.events.find(e => e[0] === 'bind')[1], {
      bundleName: bundle, abilityName: 'FlClashVpnAbility', parameters: { flclashHostBinding: '1' },
    });
    runtime.startBackgroundTask();
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(h.events.find(e => e[0] === 'agent')[1].wants, [{ bundleName: bundle, abilityName: 'EntryAbility' }]);
    runtime.stopBackgroundTask();
    runtime.unbindVpnExtension();
    assert.equal(h.timers.size, 0);
    assert.ok(h.events.some(e => e[0] === 'unbind' && e[1] === 7));
  });

  test(`${bundle}: extension config excludes itself and binding pullup only stops`, async () => {
    const h = harness(bundle);
    const ability = h.ability();
    await ability.onCreate({ parameters: { socketPath: '/sandbox/vpn.sock', optionsJson: JSON.stringify(options) } });
    assert.deepEqual(h.events.find(e => e[0] === 'create')[1].blockedApplications, [bundle]);
    await ability.onDestroy();
    assert.equal(h.events.filter(e => e[0] === 'destroy').length, 1);
    assert.equal(h.events.filter(e => e[0] === 'closeConnection').length, 1);
    h.events.length = 0;
    await h.ability().onCreate({ parameters: { flclashHostBinding: '1' } });
    assert.deepEqual(h.events, [['stop', { bundleName: bundle, abilityName: 'FlClashVpnAbility' }]]);
  });

  test(`${bundle}: application list modes preserve inputs and do not duplicate identity`, () => {
    const h = harness(bundle);
    const { resolveOhosVpnApplicationLists: resolve } = h.load(`${root}/vpn/vpn_config.ts`);
    const access = { enable: true, mode: 'rejectSelected', acceptList: ['other.app'], rejectList: ['blocked.app', bundle] };
    assert.deepEqual(resolve(bundle, access).blockedApplications, ['blocked.app', bundle]);
    access.mode = 'acceptSelected';
    assert.deepEqual(resolve(bundle, access).trustedApplications, ['other.app', bundle]);
    assert.deepEqual(access.acceptList, ['other.app']);
    assert.deepEqual(access.rejectList, ['blocked.app', bundle]);
  });
}

for (const error of [Object.assign(new Error('permission denied'), { code: 201 }), { code: 16000011, message: 'component missing' }, new Error('ordinary failure')]) {
  test(`start boundary propagates ${error.code ?? 'ordinary Error'} unchanged`, async () => {
    const h = harness('com.adaway.clash');
    h.vpn.startVpnExtensionAbility = async () => { throw error; };
    const machine = h.machine();
    await assert.rejects(machine.startVpnExtension(options), actual => actual === error && actual.message === error.message && actual.code === error.code);
    assert.equal(machine.extensionStarted, false);
    assert.equal(h.events.length, 0);
  });

  test(`runner classifies ${error.code ?? 'ordinary Error'} and retires exactly once`, async () => {
    const h = harness('com.adaway.clash');
    const machine = h.machine();
    machine.startVpnExtension = async () => { throw error; };
    const result = await machine.startRunner(options, () => true, () => { throw new Error('must not commit'); });
    assert.equal(result, false);
    assert.equal(machine.lastStartFailure === 'vpn_permission', error.code === 201);
    assert.equal(h.events.filter(e => e[0] === 'usageEnd').length, 1);
    assert.deepEqual(h.events.filter(e => e[0] !== 'log'), [['hostUnbind'], ['backgroundStop'], ['hostUnbind'], ['backgroundStop'], ['rpc', 'engine.stop'], ['usageEnd']]);
    assert.equal(machine.pendingTun, null);
    assert.equal(h.timers.size, 0);
  });

  test(`extension failure ${error.code ?? 'ordinary Error'} preserves rejection after cleanup`, async () => {
    const h = harness('com.adaway.clash');
    h.connection.create = async () => { throw error; };
    const ability = h.ability();
    await assert.rejects(ability.onCreate({ parameters: { socketPath: '/sandbox/vpn.sock', optionsJson: JSON.stringify(options) } }), actual => actual === error);
    assert.equal(h.events.filter(e => e[0] === 'destroy').length, 1);
    assert.equal(h.events.filter(e => e[0] === 'closeConnection').length, 1);
    assert.equal(h.events.find(e => e[0] === 'status')[2], 'failed');
    await ability.onDestroy();
    assert.equal(h.events.filter(e => e[0] === 'destroy').length, 1);
    assert.equal(h.events.filter(e => e[0] === 'closeConnection').length, 1);
  });
}

test('stop keeps background only when requested and is idempotent', async () => {
  const h = harness('com.adaway.clash');
  const machine = h.machine();
  machine.extensionStarted = true;
  await machine.stopVpnExtension(true);
  assert.deepEqual(h.events.map(e => e[0]), ['hostUnbind', 'stop']);
  await machine.stopVpnExtension();
  assert.deepEqual(h.events.slice(-2).map(e => e[0]), ['hostUnbind', 'backgroundStop']);
  assert.equal(h.events.filter(e => e[0] === 'stop').length, 1);
});

for (const bundle of ['com.follow.clash', 'com.adaway.clash']) {
  test(`${bundle}: identity comes only from applicationInfo.name`, () => {
    const h = harness(bundle);
    const { resolveOhosBundleName } = h.load(`${root}/plugins/vpn_identity.ts`);
    assert.equal(resolveOhosBundleName({ name: bundle }), bundle);
    assert.throws(() => resolveOhosBundleName({ name: '  ' }), /bundle name is unavailable/);
    const runtime = h.runtime();
    assert.throws(() => runtime.bundleName, /context is unavailable/);
    h.context.abilityInfo.bundleName = 'wrong.bundle';
    runtime.setAbilityContext(h.context);
    assert.equal(runtime.bundleName, bundle);
  });
}

for (const error of [Object.assign(new Error('permission denied'), { code: 201 }),
  { code: 16000011, message: 'component missing', secret: 'must-not-serialize' },
  new Error('ordinary permission denied 201')]) {
  test(`codec preserves only code/message for ${error.code ?? 'ordinary Error'}`, () => {
    const h = harness('com.adaway.clash');
    const codec = h.load(`${root}/plugins/vpn_error.ts`);
    const encoded = codec.encodeVpnFailure(error);
    assert.deepEqual(JSON.parse(encoded), { vpnFailure: true, message: error.message,
      ...(error.code === undefined ? {} : { code: error.code }) });
    const decoded = codec.decodeVpnFailure(encoded);
    assert.equal(decoded.message, error.message);
    assert.equal(decoded.code, error.code);
    assert.equal(codec.isVpnPermissionError(decoded), error.code === 201);
  });

  for (const type of ['failed', 'status']) {
    test(`${type}: extension failure ${error.code ?? 'ordinary Error'} reaches real tunnel waiter`, async () => {
      const h = harness('com.adaway.clash');
      h.connection.create = async () => { throw error; };
      await assert.rejects(h.ability().onCreate({ parameters: {
        socketPath: '/sandbox/vpn.sock', optionsJson: JSON.stringify(options),
      } }), actual => actual === error);
      const message = h.events.find(e => e[0] === 'status')[3];
      const machine = h.machine();
      const pending = machine.startVpnTunnel(options, () => true);
      machine.onVpnEvent(JSON.stringify({ type, state: 'failed', message }));
      await assert.rejects(pending, actual => actual.message === error.message && actual.code === error.code);
      assert.equal(machine.lastStartFailure === 'vpn_permission', error.code === 201);
      assert.equal(machine.pendingTun, null);
      assert.equal(h.timers.size, 0);
    });
  }
}

test('legacy and malformed envelopes remain ordinary errors', () => {
  const h = harness('com.adaway.clash');
  const codec = h.load(`${root}/plugins/vpn_error.ts`);
  for (const message of ['permission denied 201', '{broken', 'null', '{"vpnFailure":true,"code":201}', '{"code":201,"message":"denied"}']) {
    const error = codec.decodeVpnFailure(message);
    assert.equal(error.message, message);
    assert.equal(error.code, undefined);
    assert.equal(codec.isVpnPermissionError(error), false);
  }
});

for (const phase of ['tun.start', 'engine.start']) {
  test(`${phase} code 201 is not VPN permission and retires adopted TUN`, async () => {
    const h = harness('com.adaway.clash');
    const error = Object.assign(new Error(`${phase} denied`), { code: 201 });
    h.native.adoptFd = () => 22;
    h.rpc.call = async method => { h.events.push(['rpc', method]); if (method === phase) throw error; };
    const machine = h.machine();
    const pending = machine.startRunner(options, () => true, () => { throw new Error('must not commit'); });
    machine.onVpnEvent(JSON.stringify({ type: 'tun', fd: 11 }));
    assert.equal(await pending, false);
    assert.equal(machine.lastStartFailure, null);
    assert.equal(h.events.filter(e => e[0] === 'rpc' && e[1] === 'tun.stop').length, 1);
    assert.equal(h.events.filter(e => e[0] === 'rpc' && e[1] === 'engine.stop').length, 1);
    assert.equal(h.events.filter(e => e[0] === 'usageEnd').length, 1);
    assert.equal(h.timers.size, 0);
  });
}

test('synchronous connection creation failure reports original error and closes host once', async () => {
  const h = harness('com.adaway.clash');
  const error = { code: 401, message: 'invalid connection' };
  h.vpn.createVpnConnection = () => { throw error; };
  const ability = h.ability();
  await assert.rejects(ability.onCreate({ parameters: { socketPath: '/sandbox/vpn.sock', optionsJson: JSON.stringify(options) } }), actual => actual === error);
  assert.deepEqual(JSON.parse(h.events.find(e => e[0] === 'status')[3]), { vpnFailure: true, code: 401, message: error.message });
  await ability.onDestroy();
  assert.equal(h.events.filter(e => e[0] === 'destroy').length, 0);
  assert.equal(h.events.filter(e => e[0] === 'closeConnection').length, 1);
});
