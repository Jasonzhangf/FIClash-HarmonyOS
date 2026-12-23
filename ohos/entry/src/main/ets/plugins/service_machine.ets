import Want from '@ohos.app.ability.Want';
import vpnExtension from '@ohos.net.vpnExtension';
import {
  RunId,
  ServiceObservation,
  SharedState,
  VpnOptions,
  defaultSharedState,
  parseSharedState,
} from './service_models';
import { EmptyParams, nativeBridge, ServiceRpc } from './service_rpc';
import {
  buildOhosVpnLinkAddresses,
  resolveOhosTunMtu,
} from '../vpn/vpn_config';
import { stringifyError } from './error_utils';
import { decodeVpnFailure, isVpnPermissionError } from './vpn_error';

const VPN_ABILITY_NAME = 'FlClashVpnAbility';
const VPN_SOCKET_NAME = 'flclash-vpn.sock';
const TUN_WAIT_TIMEOUT_MS = 30000;
const NO_CONFIG_MESSAGE = 'No configuration found.';
const INVALID_CONFIG_MESSAGE = 'Invalid configuration.';
const HOST_BINDING_MARK = 'flclashHostBinding';
// Recovery after the extension dies on its own: 2s, 15s, 1min, 5min, at most 4 in 30 minutes.
const RECOVERY_DELAYS_MS: Array<number> = [2000, 15000, 60000, 300000];
const RECOVERY_WINDOW_MS = 30 * 60 * 1000;

type RunState = 'started' | 'starting' | 'stopping' | 'stopped';
type OpenRun = 'ordinary' | 'boot';
type Delivery = 'offered' | 'preparing' | 'submitted';

export interface ServiceHost {
  readonly filesDir: string;
  readonly sdkInt: number;
  readonly bundleName: string;
  log(message: string): void;
  showToast(message: string): void;
  emitObservation(observation: ServiceObservation): void;
  notifyStopped(revision: number, control: number): void;
  loadStoredState(): SharedState;
  endRunUsage(): void;
  startBackgroundTask(): void;
  stopBackgroundTask(): void;
  bindVpnExtension(): void;
  unbindVpnExtension(): void;
  vpnBindingLost(): boolean;
  canRecoverNow(): boolean;
}

interface ArbiterToken {
  id: number;
  running: boolean;
}

interface Command {
  channel: number;
  revision: number | null;
  request: ArbiterToken;
  open: OpenRun;
  delivery: Delivery;
  control: number | null;
  pending: boolean;
}

interface Runtime {
  run: RunId;
  options: VpnOptions;
  startedAt: number;
  satisfiedBy: number | null;
}

interface PendingTun {
  resolve: (fd: number) => void;
  reject: (error: Error) => void;
  timer: number;
  admitted: () => boolean;
}

interface PendingWaiter {
  command: Command;
  resolve: () => void;
}

interface TokenSlot {
  stop: ArbiterToken | null;
}

interface CommandSlot {
  command: Command | null;
}

interface CoreInitParams {
  home: string;
  sdkInt: number;
}

interface TunSource {
  kind: string;
  handle: number;
}

interface TunStartParams {
  source: TunSource;
  mtu: number;
  address: Array<string>;
  dns: Array<string>;
  congestionController?: string;
}

interface VpnEvent {
  type?: string;
  fd?: number;
  state?: string;
  message?: string;
}

interface CoreStatsParams {
  view: string;
}

export class ServiceController {
  private readonly host: ServiceHost;
  private readonly rpc: ServiceRpc;
  private readonly channel = 1;
  private readonly generation: number;

  private arbiter: ArbiterToken = { id: 0, running: false };
  private nextToken = 1;
  private intent = 0;
  private outstanding = 0;
  private failure: string | null = null;
  private sequence = 0;
  private transition: RunState | null = null;
  private runtime: Runtime | null = null;
  private command: Command | null = null;
  private synced: SharedState | null = null;
  private sharedState: SharedState = defaultSharedState();
  private listener: number | null = null;
  private seen = 0;
  private detached = false;

  private binding: RunId | null = null;
  private bindingUp = false;
  private bindingMode = '';
  private tunAdopted = false;
  private extensionStarted = false;
  private pendingTun: PendingTun | null = null;
  private serial = 0;
  private pendingWaiters: Array<PendingWaiter> = [];
  private recoveryTimer = 0;
  private recoveryAttempts: Array<number> = [];
  private recoveryStopped = false;
  private retireInFlight = false;
  private tunMissing = 0;

  constructor(host: ServiceHost, rpc: ServiceRpc) {
    this.host = host;
    this.rpc = rpc;
    this.generation = Math.floor(Math.random() * 0x7fffffff) + 1;
  }

  get socketPath(): string {
    return `${this.host.filesDir}/${VPN_SOCKET_NAME}`;
  }

  get isAttached(): boolean {
    return !this.detached;
  }

  detach(): void {
    this.detached = true;
    this.listener = null;
  }

  setListener(listener: number | null): void {
    this.listener = listener;
  }

  // ---------------------------------------------------------------- shared state

  applySharedState(state: SharedState): void {
    this.synced = state;
    this.sharedState = state;
    this.publish();
  }

  restoreSharedState(stored: SharedState): SharedState {
    this.sharedState = this.synced !== null ? this.synced : stored;
    this.publish();
    return this.sharedState;
  }

  get state(): SharedState {
    return this.sharedState;
  }

  // ---------------------------------------------------------------- observation

  private currentToken(): ArbiterToken {
    return this.arbiter;
  }

  private request(running: boolean): ArbiterToken {
    this.arbiter = { id: this.nextToken++, running };
    return this.arbiter;
  }

  private isCurrent(token: ArbiterToken): boolean {
    return token.id === this.arbiter.id;
  }

  private isRunRequested(): boolean {
    return this.arbiter.running;
  }

  private currentCommand(): Command | null {
    const command = this.command;
    if (command === null || !this.isCurrent(command.request)) {
      return null;
    }
    return command;
  }

  private liveRuntime(): Runtime | null {
    const runtime = this.runtime;
    if (runtime === null || runtime.satisfiedBy === null) {
      return null;
    }
    return this.holds(runtime.run) ? runtime : null;
  }

  private holds(run: RunId): boolean {
    return this.binding !== null && this.bindingUp &&
      this.binding.generation === run.generation &&
      this.binding.serial === run.serial;
  }

  private newCommand(
    revision: number | null,
    request: ArbiterToken,
    open: OpenRun,
    control: number | null,
  ): Command {
    return {
      channel: this.channel,
      revision,
      request,
      open,
      delivery: 'preparing',
      control,
      pending: false,
    };
  }

  private replace(running: boolean): ArbiterToken {
    if (!running) {
      if (this.runtime !== null) {
        this.runtime.satisfiedBy = null;
      }
      if (this.command !== null) {
        this.command.open = 'ordinary';
      }
      this.clearRecovery();
    }
    this.failure = null;
    this.intent++;
    return this.request(running);
  }

  // ---------------------------------------------------------------- recovery

  private clearRecovery(): void {
    if (this.recoveryTimer !== 0) {
      clearTimeout(this.recoveryTimer);
      this.recoveryTimer = 0;
    }
  }

  private resetRecoveryBudget(): void {
    this.clearRecovery();
    this.recoveryAttempts = [];
    this.recoveryStopped = false;
  }

  private canRecover(): boolean {
    return !this.detached && this.isRunRequested() && this.host.canRecoverNow();
  }

  private scheduleRecovery(): void {
    if (this.recoveryTimer !== 0 || this.recoveryStopped) {
      return;
    }
    const now = Date.now();
    this.recoveryAttempts = this.recoveryAttempts.filter(
      (at: number) => now - at < RECOVERY_WINDOW_MS,
    );
    if (this.recoveryAttempts.length >= RECOVERY_DELAYS_MS.length) {
      this.recoveryStopped = true;
      this.host.log('VPN recovery budget is spent; waiting for the app to return');
      const stopped = this.settleStopped(this.arbiter);
      if (stopped !== null) {
        this.notifyStopped(stopped);
      }
      return;
    }
    const delay = RECOVERY_DELAYS_MS[this.recoveryAttempts.length];
    this.host.log(`VPN extension lost; recovering in ${delay}ms`);
    this.recoveryTimer = setTimeout(() => {
      this.recoveryTimer = 0;
      this.recoveryAttempts.push(Date.now());
      void this.recoverRun();
    }, delay);
  }

  // The app came back to the front: the continuous task can be renewed and a recovery that
  // waited out the background gets a fresh budget.
  handleForeground(): void {
    if (!this.isRunRequested() || this.binding !== null || this.runtime !== null) {
      return;
    }
    this.recoveryAttempts = [];
    this.recoveryStopped = false;
    this.clearRecovery();
    void this.recoverRun();
  }

  // Runs on the live-view beat so no extra timer is added: the tunnel must still exist while
  // the run claims to be up, and the extension must still be bound to this host.
  healthCheck(): void {
    if (this.detached || this.binding === null || !this.bindingUp || this.runtime === null) {
      return;
    }
    if (!this.runtime.options.enable) {
      return;
    }
    if (this.host.vpnBindingLost()) {
      this.host.log('VPN extension binding is gone while the run is live; recovering');
      this.handleBindingLost();
      return;
    }
    void this.checkTunnel();
  }

  private async checkTunnel(): Promise<void> {
    const runtime = this.liveRuntime();
    if (runtime === null) {
      return;
    }
    try {
      const params: CoreStatsParams = { view: 'detail' };
      const raw = await this.rpc.call('core.stats', params, 15000);
      if (this.liveRuntime() !== runtime) {
        return;
      }
      let tun: Object | null | undefined = null;
      if (raw !== null) {
        const record = raw as Record<string, Object>;
        tun = record['tun'];
      }
      if (tun !== null && tun !== undefined) {
        this.tunMissing = 0;
        return;
      }
      this.tunMissing++;
      this.host.log(`TUN stack is not reporting (${this.tunMissing}/2)`);
      if (this.tunMissing >= 2) {
        this.tunMissing = 0;
        this.handleBindingLost();
      }
    } catch (error) {
      this.host.log(`Core stats check failed: ${stringifyError(error)}`);
    }
  }

  private async recoverRun(): Promise<void> {
    if (!this.canRecover() || this.binding !== null || this.runtime !== null) {
      return;
    }
    const options = this.sharedState.vpnOptions;
    if (options === null || !options.enable) {
      return;
    }
    const previous = this.command;
    const request = this.replace(true);
    const command = this.newCommand(
      previous !== null ? previous.revision : null,
      request,
      'ordinary',
      previous !== null ? previous.control : null,
    );
    this.command = command;
    this.submit(command, async () => {
      const started = await this.runStart(request, options, 'recover');
      if (!started && this.isCurrent(request) && this.isRunRequested()) {
        this.dropRuntime();
        this.scheduleRecovery();
      }
    });
  }

  private change(take: () => ArbiterToken): ArbiterToken {
    const request = take();
    this.publish();
    return request;
  }

  private publish(): void {
    const current = this.currentToken();
    const live = this.liveRuntime();
    let state: RunState;
    if (this.transition !== null) {
      state = this.transition;
    } else if (live !== null && live.satisfiedBy === current.id) {
      state = 'started';
    } else if (current.running) {
      state = 'starting';
    } else if (this.runtime === null) {
      state = 'stopped';
    } else {
      state = 'stopping';
    }
    const active = this.currentCommand();
    const paused = !current.running && active !== null;
    const owner = active !== null && active.delivery !== 'offered' && active.channel !== 0
      ? active.control
      : null;
    const idle = state === 'stopped' && this.runtime === null && this.transition === null &&
      this.binding === null && this.outstanding === 0;
    const problem = this.failure !== null && this.command !== null && this.command.channel !== 0
      ? this.failure
      : null;
    const observation: ServiceObservation = {
      seq: ++this.sequence,
      intent: this.intent,
      wanted: current.running || paused,
      paused,
      settled: state === 'started' || idle,
      owner,
      failure: problem,
      failedControl: problem !== null && this.command !== null ? this.command.control : null,
      failedOperation: problem !== null && this.command !== null ? this.command.revision : null,
      run: live !== null ? { generation: live.run.generation, serial: live.run.serial } : null,
      actual: live !== null ? { options: live.options, startedAt: live.startedAt } : null,
    };
    this.host.emitObservation(observation);
  }

  refresh(): void {
    this.publish();
  }

  // ---------------------------------------------------------------- commands

  applySeen(revision: number): void {
    if (revision > this.seen) {
      this.seen = revision;
      this.publish();
    }
  }

  syncState(json: string): string {
    const state = parseSharedState(json);
    if (state === null) {
      return 'Invalid shared state';
    }
    this.applySharedState(state);
    return '';
  }

  claimStart(revision: number): void {
    this.change(() => {
      const request = this.replace(true);
      this.command = this.newCommand(revision, request, 'ordinary', revision);
      return request;
    });
  }

  take(revision: number): boolean {
    const offered = this.currentCommand();
    if (offered === null || offered.delivery !== 'offered') {
      return false;
    }
    offered.revision = revision;
    this.command = offered;
    this.publish();
    return true;
  }

  finish(revision: number, deliver: boolean): void {
    const command = this.currentCommand();
    if (command === null || command.channel !== this.channel || command.revision !== revision ||
      command.delivery !== 'preparing' || !command.request.running) {
      return;
    }
    const request = command.request;
    const open = command.open;
    const options = deliver ? this.sharedState.vpnOptions : null;
    this.submit(command, async () => {
      if (this.adopt(request, options)) {
        return;
      }
      if (options === null) {
        await this.abandon(request);
        return;
      }
      await this.start(request, options, 'start', open, null);
    });
  }

  restore(revision: number, autoRun: boolean): Promise<number | null> {
    const active = this.currentCommand();
    const submitted = active !== null && active.delivery === 'submitted' && active.pending;
    if (active === null || !submitted || this.liveRuntime()?.satisfiedBy === active.request.id) {
      return Promise.resolve(this.claimRestore(revision, autoRun));
    }
    const next = this.newCommand(revision, active.request, active.open, revision);
    next.delivery = 'submitted';
    next.pending = true;
    this.command = next;
    this.publish();
    return this.waitForPending(active).then(() => {
      if (this.currentCommand() !== next || this.detached) {
        return null;
      }
      return this.claimRestore(revision, false);
    });
  }

  private waitForPending(command: Command): Promise<void> {
    return new Promise<void>((resolve) => {
      this.pendingWaiters.push({ command, resolve });
    });
  }

  private claimRestore(revision: number, autoRun: boolean): number | null {
    if (this.synced === null) {
      this.sharedState = this.restoreSharedState(this.host.loadStoredState());
    }
    const live = this.liveRuntime();
    const running = this.isRunRequested();
    if (running && (live === null || live.satisfiedBy !== this.currentToken().id)) {
      return null;
    }
    if (!running && (!autoRun || this.currentCommand() !== null)) {
      return null;
    }
    const time = live !== null ? live.startedAt : 0;
    this.change(() => {
      const request = this.replace(true);
      this.command = this.newCommand(revision, request, 'ordinary', revision);
      return request;
    });
    return time;
  }

  async requestStop(expected: number | null): Promise<boolean> {
    const prior = this.currentCommand();
    if (expected !== null && !this.accepts(prior, expected)) {
      return false;
    }
    const slot: TokenSlot = { stop: null };
    this.change(() => {
      const request = this.replace(false);
      slot.stop = request;
      return request;
    });
    if (slot.stop === null) {
      return false;
    }
    return this.retirement(slot.stop);
  }

  private accepts(command: Command | null, expected: number | null): boolean {
    return command !== null && command.channel === this.channel && command.control === expected &&
      command.delivery !== 'offered';
  }

  private retirement(stop: ArbiterToken): Promise<boolean> {
    return this.trackWork(async () => {
      await this.reconcileStopped();
      return this.isCurrent(stop);
    });
  }

  private async trackWork<T>(work: () => Promise<T>): Promise<T> {
    this.outstanding++;
    try {
      return await work();
    } finally {
      this.outstanding--;
      this.publish();
    }
  }

  private submit(command: Command, work: () => Promise<void>): void {
    command.delivery = 'submitted';
    command.pending = true;
    this.outstanding++;
    void (async () => {
      try {
        await work();
      } catch (error) {
        this.host.log(`Unable to process service command: ${stringifyError(error)}`);
      } finally {
        command.pending = false;
        this.outstanding--;
        this.resolvePendingWaiters(command);
        this.publish();
      }
    })();
  }

  private resolvePendingWaiters(command: Command): void {
    const remaining: Array<PendingWaiter> = [];
    for (const waiter of this.pendingWaiters) {
      if (waiter.command === command) {
        waiter.resolve();
      } else {
        remaining.push(waiter);
      }
    }
    this.pendingWaiters = remaining;
  }

  pause(revision: number, expected: number | null): boolean {
    return this.reissue(revision, expected, false);
  }

  resume(revision: number, expected: number | null): boolean {
    return this.reissue(revision, expected, true);
  }

  private reissue(revision: number, expected: number | null, running: boolean): boolean {
    const previous = this.currentCommand();
    if (previous === null || !this.accepts(previous, expected)) {
      return false;
    }
    const slot: TokenSlot = { stop: null };
    this.change(() => {
      const request = this.replace(running);
      this.command = this.newCommand(revision, request, previous.open, revision);
      if (!running) {
        slot.stop = request;
      }
      return request;
    });
    if (slot.stop !== null) {
      void this.retirement(slot.stop);
    }
    return true;
  }

  async restart(revision: number, expected: number, run: RunId): Promise<boolean> {
    const previous = this.currentCommand();
    const live = this.liveRuntime();
    const options = this.sharedState.vpnOptions;
    if (previous === null || !this.accepts(previous, expected) ||
      previous.delivery !== 'submitted' || this.transition !== null || live === null ||
      live.run.generation !== run.generation || live.run.serial !== run.serial ||
      live.satisfiedBy !== previous.request.id || options === null) {
      return false;
    }
    const slot: CommandSlot = { command: null };
    this.change(() => {
      const request = this.replace(true);
      const command = this.newCommand(revision, request, 'ordinary', expected);
      this.command = command;
      slot.command = command;
      return request;
    });
    const command = slot.command;
    if (command === null) {
      return false;
    }
    return new Promise<boolean>((resolve) => {
      this.submit(command, async () => {
        await this.startRun(command.request, options, 'restart');
        resolve(this.liveRuntime()?.satisfiedBy === command.request.id);
      });
    });
  }

  // ---------------------------------------------------------------- lifecycle

  private adopt(request: ArbiterToken, options: VpnOptions | null): boolean {
    const live = this.liveRuntime();
    if (live === null || !this.isCurrent(request)) {
      return false;
    }
    if (options !== null && (live.options.enable !== options.enable)) {
      return false;
    }
    live.satisfiedBy = request.id;
    this.publish();
    return true;
  }

  private commit(candidate: Runtime): boolean {
    const accepted = candidate.satisfiedBy === this.arbiter.id && this.holds(candidate.run);
    if (accepted) {
      this.runtime = candidate;
      if (this.command !== null) {
        this.command.open = 'ordinary';
      }
    }
    return accepted;
  }

  private async start(
    request: ArbiterToken,
    options: VpnOptions,
    kind: string,
    open: OpenRun,
    state: SharedState | null,
  ): Promise<void> {
    try {
      await this.openRun(request, options, kind, open, state);
    } catch (error) {
      this.host.log(`Unable to process service start request: ${stringifyError(error)}`);
      await this.abandon(request, 'service');
    }
  }

  private async openRun(
    request: ArbiterToken,
    options: VpnOptions,
    kind: string,
    open: OpenRun,
    state: SharedState | null,
  ): Promise<void> {
    if (state !== null && !(await this.setupCore(request, state))) {
      await this.abandon(request);
      return;
    }
    if (!this.isCurrent(request)) {
      await this.abandon(request);
      return;
    }
    await this.startRun(request, options, kind);
  }

  private async startRun(
    request: ArbiterToken,
    options: VpnOptions,
    kind: string,
  ): Promise<void> {
    if (!this.isCurrent(request)) {
      await this.abandon(request);
      return;
    }
    const started = await this.runStart(request, options, kind);
    if (!started) {
      await this.abandon(request, this.lastStartFailure !== null ? this.lastStartFailure : 'service');
    }
  }

  private lastStartFailure: string | null = null;

  private async runStart(
    request: ArbiterToken,
    options: VpnOptions,
    kind: string,
  ): Promise<boolean> {
    if (!this.isCurrent(request)) {
      return false;
    }
    this.lastStartFailure = null;
    const startedAt = Date.now();
    let started = false;
    this.transition = 'starting';
    this.publish();
    try {
      if (this.binding !== null && (kind === 'restart' || this.runtime?.satisfiedBy === null)) {
        await this.stopService();
      }
      if (!this.isCurrent(request)) {
        return false;
      }
      started = await this.startRunner(options, () => this.isCurrent(request), (run: RunId) => {
        return this.commit({ run, options, startedAt, satisfiedBy: request.id });
      });
    } finally {
      this.transition = null;
      this.publish();
    }
    if (!started) {
      this.dropRuntime();
    }
    return started && this.isCurrent(request);
  }

  private dropRuntime(): void {
    this.runtime = null;
    this.publish();
  }

  private async setupCore(request: ArbiterToken, state: SharedState): Promise<boolean> {
    if (!this.isCurrent(request)) {
      return false;
    }
    this.host.showToast(state.startTip);
    if (state.setupParams === null) {
      this.host.showToast(INVALID_CONFIG_MESSAGE);
      return false;
    }
    try {
      await this.quickSetup(state.setupParams);
      return true;
    } catch (error) {
      const message = stringifyError(error);
      this.host.log(`Unable to set up core: ${message}`);
      this.host.showToast(message.length > 0 ? message : INVALID_CONFIG_MESSAGE);
      return false;
    }
  }

  private async quickSetup(setupParams: Object): Promise<void> {
    const init: CoreInitParams = {
      home: this.host.filesDir,
      sdkInt: this.host.sdkInt,
    };
    await this.rpc.call('core.init', init, 60000);
    try {
      await this.rpc.call('mitm.certificate', new EmptyParams(), 60000);
    } catch (error) {
      this.host.log(`mitm.certificate failed: ${stringifyError(error)}`);
    }
    await this.rpc.call('config.apply', setupParams, 60000);
  }

  private async abandon(request: ArbiterToken, failure: string | null = null): Promise<void> {
    const stopped = this.settleStopped(request);
    await this.reconcileStopped();
    if (stopped === null) {
      return;
    }
    if (failure === 'service') {
      this.host.log('Failed to start service.');
    }
    this.notifyStopped(stopped, failure);
  }

  private settleStopped(request: ArbiterToken | null): ArbiterToken | null {
    let stopped: ArbiterToken | null = null;
    if (request !== null && this.isCurrent(request)) {
      stopped = this.replace(false);
    }
    this.publish();
    return stopped;
  }

  private notifyStopped(stopped: ArbiterToken, failure: string | null = null): void {
    if (failure !== null && this.isCurrent(stopped)) {
      this.failure = failure;
      this.publish();
    }
    const report = this.stopReport(() => this.isCurrent(stopped));
    if (report !== null) {
      this.host.notifyStopped(report[0], report[1]);
    }
  }

  private stopReport(stillCurrent: () => boolean): [number, number] | null {
    const command = this.command;
    if (command === null || !stillCurrent() || this.detached || command.channel !== this.channel) {
      return null;
    }
    if (command.revision === null || command.control === null) {
      return null;
    }
    return [command.revision, command.control];
  }

  private async reconcileStopped(unbound: boolean = true): Promise<void> {
    if (this.runtime !== null && this.runtime.satisfiedBy !== null) {
      return;
    }
    if (this.runtime !== null || this.binding !== null) {
      await this.stopLocked();
    } else if (unbound && this.currentCommand()?.delivery !== 'submitted') {
      await this.stopService();
    }
  }

  private async stopLocked(): Promise<void> {
    await this.transitioning('stopping', async () => {
      await this.stopService();
    });
  }

  private async stopService(): Promise<void> {
    try {
      await this.retireRunner();
    } catch (error) {
      this.host.log(`Unable to stop service: ${stringifyError(error)}`);
    }
    this.dropRuntime();
  }

  private async transitioning(state: RunState, block: () => Promise<void>): Promise<void> {
    this.transition = state;
    this.publish();
    try {
      await block();
    } finally {
      this.transition = null;
      this.publish();
    }
  }

  handleBindingLost(): void {
    if (this.retireInFlight || (this.binding === null && this.runtime === null)) {
      return;
    }
    this.retireInFlight = true;
    const current = this.arbiter;
    const runtime = this.runtime;
    const recover = this.isRunRequested() && this.host.canRecoverNow();
    // While the run is still wanted the teardown stays silent: the observation keeps
    // reporting the run as starting until the recovery brings it back.
    const stopped = !recover && runtime !== null && runtime.satisfiedBy === current.id
      ? this.settleStopped(current)
      : null;
    this.runtime = null;
    this.publish();
    void (async () => {
      try {
        await this.transitioning('stopping', async () => {
          await this.retireRunner(recover);
        });
        if (stopped !== null) {
          this.notifyStopped(stopped);
        }
        if (recover) {
          this.scheduleRecovery();
        }
      } finally {
        this.retireInFlight = false;
      }
    })();
  }

  // ---------------------------------------------------------------- runner

  private async startRunner(
    options: VpnOptions,
    admitted: () => boolean,
    commit: (run: RunId) => boolean,
  ): Promise<boolean> {
    const run: RunId = { generation: this.generation, serial: ++this.serial };
    this.binding = run;
    this.bindingUp = false;
    this.bindingMode = options.enable ? 'vpn' : 'proxy';
    try {
      if (options.enable) {
        await this.startVpnTunnel(options, admitted);
      }
      await this.rpc.call('engine.start');
      this.bindingUp = true;
      if (!commit(run)) {
        await this.retireRunner();
        return false;
      }
      this.resetRecoveryBudget();
      return true;
    } catch (error) {
      this.host.log(`Unable to start service: ${stringifyError(error)}`);
      await this.retireRunner();
      return false;
    }
  }

  private async startVpnTunnel(options: VpnOptions, admitted: () => boolean): Promise<void> {
    const tun = this.waitForTun(admitted);
    let fd: number;
    try {
      const results = await Promise.all([this.startVpnExtension(options), tun]);
      fd = results[1] as number;
    } catch (error) {
      if (isVpnPermissionError(error)) {
        this.lastStartFailure = 'vpn_permission';
      }
      await this.stopVpnExtension();
      return Promise.reject(error);
    }
    if (!admitted()) {
      nativeBridge.closeFd(fd);
      throw new Error('The run ended before its tunnel was handed over');
    }
    const handle = nativeBridge.adoptFd(fd);
    if (handle === 0) {
      throw new Error('The core is not running for the TUN descriptor');
    }
    this.tunAdopted = true;
    if (!nativeBridge.setPlatformHost(true)) {
      throw new Error(`Unable to install the platform host: ${nativeBridge.lastError()}`);
    }
    const address: Array<string> = [];
    address.push('172.19.0.1/30');
    if (options.ipv6) {
      address.push('fdfe:dcba:9876::1/126');
    }
    const dns: Array<string> = ['0.0.0.0'];
    const source: TunSource = { kind: 'inherited', handle: handle };
    const params: TunStartParams = {
      source: source,
      mtu: resolveOhosTunMtu(options.mtu),
      address: address,
      dns: dns,
    };
    if (options.congestionController.length > 0) {
      params.congestionController = options.congestionController;
    }
    await this.rpc.call('tun.start', params, 60000);
  }

  private waitForTun(admitted: () => boolean): Promise<number> {
    return new Promise<number>((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pendingTun !== null) {
          this.pendingTun = null;
          reject(new Error('Timed out waiting for the VPN extension'));
        }
      }, TUN_WAIT_TIMEOUT_MS);
      this.pendingTun = { resolve, reject, timer, admitted };
    });
  }

  private async startVpnExtension(options: VpnOptions): Promise<void> {
    const want: Want = {
      bundleName: this.host.bundleName,
      abilityName: VPN_ABILITY_NAME,
      parameters: {
        socketPath: this.socketPath,
        optionsJson: JSON.stringify(options),
      },
    };
    this.extensionStarted = true;
    try {
      await vpnExtension.startVpnExtensionAbility(want);
    } catch (error) {
      this.extensionStarted = false;
      return Promise.reject(error);
    }
    this.host.startBackgroundTask();
    // Binding the extension keeps its process above the kill-first priority: with the UI
    // process holding a continuous task and the extension bound, the pair lands at 200/300
    // instead of 200/500. A binding that fails is not retried on the same host.
    this.host.bindVpnExtension();
  }

  private async stopVpnExtension(keepBackground: boolean = false): Promise<void> {
    this.clearRecovery();
    this.host.unbindVpnExtension();
    if (!keepBackground) {
      this.host.stopBackgroundTask();
    }
    if (!this.extensionStarted) {
      return;
    }
    this.extensionStarted = false;
    const want: Want = {
      bundleName: this.host.bundleName,
      abilityName: VPN_ABILITY_NAME,
    };
    try {
      await vpnExtension.stopVpnExtensionAbility(want);
    } catch (error) {
      this.host.log(`Unable to stop the VPN extension: ${stringifyError(error)}`);
    }
  }

  onVpnEvent(payload: string): void {
    let event: VpnEvent;
    try {
      event = JSON.parse(payload) as VpnEvent;
    } catch (error) {
      return;
    }
    if (event.type === 'tun') {
      const fd = event.fd ?? -1;
      const pending = this.pendingTun;
      this.pendingTun = null;
      if (pending === null) {
        if (fd >= 0) {
          nativeBridge.closeFd(fd);
        }
        return;
      }
      clearTimeout(pending.timer);
      if (fd < 0) {
        pending.reject(new Error('The VPN extension did not pass a TUN descriptor'));
        return;
      }
      pending.resolve(fd);
      return;
    }
    if (event.type === 'failed') {
      const pending = this.pendingTun;
      this.pendingTun = null;
      if (pending !== null) {
        clearTimeout(pending.timer);
        pending.reject(decodeVpnFailure(event.message ?? 'VPN extension failed'));
      }
      this.host.log(`VPN extension failed: ${event.message ?? ''}`);
      return;
    }
    if (event.type === 'status') {
      if (event.state === 'failed') {
        const pending = this.pendingTun;
        this.pendingTun = null;
        if (pending !== null) {
          clearTimeout(pending.timer);
          pending.reject(decodeVpnFailure(event.message ?? 'VPN extension failed'));
        }
        this.host.log(`VPN extension failed: ${event.message ?? ''}`);
      }
      return;
    }
    if (event.type === 'lost') {
      const pending = this.pendingTun;
      this.pendingTun = null;
      if (pending !== null) {
        clearTimeout(pending.timer);
        pending.reject(new Error('The VPN extension disconnected'));
      }
      if (this.binding !== null) {
        this.handleBindingLost();
      }
    }
  }

  private async retireRunner(keepBackground: boolean = false): Promise<void> {
    this.binding = null;
    this.bindingUp = false;
    this.bindingMode = '';
    const pending = this.pendingTun;
    this.pendingTun = null;
    if (pending !== null) {
      clearTimeout(pending.timer);
      pending.reject(new Error('The run ended before its tunnel was handed over'));
    }
    if (this.tunAdopted) {
      this.tunAdopted = false;
      try {
        await this.rpc.call('tun.stop');
      } catch (error) {
        this.host.log(`tun.stop failed: ${stringifyError(error)}`);
      }
      nativeBridge.setPlatformHost(false);
    }
    await this.stopVpnExtension(keepBackground);
    try {
      await this.rpc.call('engine.stop');
    } catch (error) {
      this.host.log(`engine.stop failed: ${stringifyError(error)}`);
    }
    this.host.endRunUsage();
  }
}
