import common from '@ohos.app.ability.common';
import Want from '@ohos.app.ability.Want';
import wantAgent, { WantAgent } from '@ohos.app.ability.wantAgent';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import { notificationManager } from '@kit.NotificationKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  ServiceObservation,
  SharedState,
  defaultSharedState,
  parseSharedState,
} from './service_models';
import { ServiceController, ServiceHost } from './service_machine';
import { ServiceRpc, nativeBridge } from './service_rpc';
import { UsageSpool } from './usage_spool';
import { stringifyError } from './error_utils';
import { resolveOhosBundleName } from './vpn_identity';

const SHARED_STATE_FILE = 'flclash-shared-state.json';
const USAGE_COLLECT_INTERVAL_MS = 60 * 1000;
const ENTRY_ABILITY_NAME = 'EntryAbility';
const KEEP_ALIVE_REQUEST_CODE = 1001;
const VPN_ABILITY_NAME = 'FlClashVpnAbility';
const HOST_BINDING_MARK = 'flclashHostBinding';

type ContinuousTaskState = 'idle' | 'active' | 'suspended' | 'cancelled';

interface ConnectionSlot {
  connection: number;
}

export interface RuntimeBridge {
  emitObservation(observation: ServiceObservation): void;
  notifyStopped(revision: number, control: number): void;
  showToast(message: string): void;
  onUsageKept(): void;
}

class ServiceRuntime implements ServiceHost {
  readonly rpc = new ServiceRpc();
  private _filesDir = '';
  private _sdkInt = 0;
  private _controller: ServiceController | null = null;
  private _spool: UsageSpool | null = null;
  private bridge: RuntimeBridge | null = null;
  private usageTimer = 0;
  private runActive = false;
  private hostStarted = false;
  private abilityContext: common.UIAbilityContext | null = null;
  private backgroundTask = false;
  private backgroundTaskNotification:
    backgroundTaskManager.ContinuousTaskNotification | null = null;
  private keepAliveAgent: WantAgent | null = null;
  private keepAliveTimer = -1;
  private keepAliveProgress = 0;
  private foreground = true;
  private taskState: ContinuousTaskState = 'idle';
  private taskCancelledByUser = false;
  private taskCallbacksBound = false;
  private vpnBinding = -1;
  private vpnBindFailed = false;

  get filesDir(): string {
    return this._filesDir;
  }

  get bundleName(): string {
    const context = this.abilityContext;
    if (context === null) {
      throw new Error('The UI ability context is unavailable');
    }
    return resolveOhosBundleName(context.applicationInfo);
  }

  get sdkInt(): number {
    return this._sdkInt;
  }

  setAbilityContext(context: common.UIAbilityContext): void {
    this.abilityContext = context;
  }

  get controller(): ServiceController {
    if (this._controller === null) {
      throw new Error('Service runtime is not initialized');
    }
    return this._controller;
  }

  get spool(): UsageSpool {
    if (this._spool === null) {
      throw new Error('Service runtime is not initialized');
    }
    return this._spool;
  }

  ensure(filesDir: string, sdkInt: number, bridge: RuntimeBridge): void {
    this._filesDir = filesDir;
    this._sdkInt = sdkInt;
    this.bridge = bridge;
    if (this._controller === null) {
      this._controller = new ServiceController(this, this.rpc);
      this._spool = new UsageSpool(filesDir, this.rpc, () => this.handleUsageKept());
    }
    this.watchContinuousTask();
  }

  attachBridge(bridge: RuntimeBridge): void {
    this.bridge = bridge;
  }

  detachBridge(bridge: RuntimeBridge): void {
    if (this.bridge === bridge) {
      this.bridge = null;
    }
  }

  startHost(): boolean {
    if (this.hostStarted) {
      return true;
    }
    this.hostStarted = nativeBridge.startVpnHost(this.controller.socketPath);
    return this.hostStarted;
  }

  // ---------------------------------------------------------------- ServiceHost

  bindVpnExtension(): void {
    const context = this.abilityContext;
    if (context === null || this.vpnBinding >= 0 || this.vpnBindFailed) {
      return;
    }
    const params: Record<string, Object> = {};
    params[HOST_BINDING_MARK] = '1';
    const want: Want = {
      bundleName: this.bundleName,
      abilityName: VPN_ABILITY_NAME,
      parameters: params,
    };
    const slot: ConnectionSlot = { connection: -1 };
    const options: common.ConnectOptions = {
      onConnect: () => {
        this.log(`VPN extension bound connection=${slot.connection}`);
      },
      onDisconnect: () => {
        this.handleVpnBindingLost(slot.connection);
      },
      onFailed: (code: number) => {
        this.vpnBindFailed = true;
        this.log(`VPN extension binding failed code=${code}`);
        if (this.vpnBinding === slot.connection) {
          this.vpnBinding = -1;
        }
      },
    };
    try {
      const connection = context.connectServiceExtensionAbility(want, options);
      slot.connection = connection;
      this.vpnBinding = connection;
    } catch (error) {
      this.vpnBindFailed = true;
      this.log(`Unable to bind the VPN extension: ${stringifyError(error)}`);
    }
  }

  unbindVpnExtension(): void {
    const connection = this.vpnBinding;
    this.vpnBinding = -1;
    this.vpnBindFailed = false;
    const context = this.abilityContext;
    if (connection < 0 || context === null) {
      return;
    }
    context.disconnectServiceExtensionAbility(connection).catch((error: Error) => {
      this.log(`Unable to unbind the VPN extension: ${stringifyError(error)}`);
    });
  }

  hasVpnBinding(): boolean {
    return this.vpnBinding >= 0;
  }

  // True when a binding existed and is gone while the run still expects one.
  vpnBindingLost(): boolean {
    return this.vpnBinding < 0 && !this.vpnBindFailed;
  }

  private handleVpnBindingLost(connection: number): void {
    if (connection < 0 || connection !== this.vpnBinding) {
      return;
    }
    this.vpnBinding = -1;
    this.log('VPN extension binding dropped');
    this._controller?.handleBindingLost();
  }

  canRecoverNow(): boolean {
    if (this.foreground) {
      return true;
    }
    return this.backgroundTask && this.taskState === 'active';
  }

  setForeground(visible: boolean): void {
    if (this.foreground === visible) {
      return;
    }
    this.foreground = visible;
    if (!visible) {
      return;
    }
    // Back in front: the system may have suspended or cancelled the continuous task while the
    // app was away, and the extension may have gone down with it.
    if (this.taskState === 'suspended' ||
      (this.taskState === 'cancelled' && !this.taskCancelledByUser)) {
      this.reapplyBackgroundTask();
    }
    this._controller?.handleForeground();
  }

  private watchContinuousTask(): void {
    if (this.taskCallbacksBound) {
      return;
    }
    this.taskCallbacksBound = true;
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info) => {
        this.taskState = 'cancelled';
        if (info.reason ===
            backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION ||
          info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL) {
          this.taskCancelledByUser = true;
        }
        this.log(`Continuous task cancelled reason=${info.reason}`);
        this.clearBackgroundTaskState();
      });
      if (this._sdkInt >= 20) {
        backgroundTaskManager.on('continuousTaskSuspend', (info) => {
          this.taskState = info.suspendState ? 'suspended' : 'active';
          this.log(
            `Continuous task suspend=${info.suspendState} reason=${info.suspendReason}`,
          );
        });
        backgroundTaskManager.on('continuousTaskActive', (info) => {
          this.taskState = 'active';
          this.log(`Continuous task active id=${info.id}`);
        });
      }
    } catch (error) {
      this.log(`Unable to watch the continuous task: ${stringifyError(error)}`);
    }
  }

  private reapplyBackgroundTask(): void {
    const context = this.abilityContext;
    if (context === null || this.taskCancelledByUser) {
      return;
    }
    this.clearBackgroundTaskState();
    void backgroundTaskManager.stopBackgroundRunning(context).catch(() => {});
    this.startBackgroundTask();
  }

  private clearBackgroundTaskState(): void {
    this.backgroundTask = false;
    if (this.keepAliveTimer !== -1) {
      clearInterval(this.keepAliveTimer);
      this.keepAliveTimer = -1;
    }
    this.backgroundTaskNotification = null;
    this.keepAliveAgent = null;
  }

  startBackgroundTask(): void {
    const context = this.abilityContext;
    if (this.backgroundTask || context === null) {
      return;
    }
    this.taskCancelledByUser = false;
    this.taskState = 'idle';
    this.backgroundTask = true;
    void (async () => {
      try {
        const info: wantAgent.WantAgentInfo = {
          wants: [{
            bundleName: this.bundleName,
            abilityName: ENTRY_ABILITY_NAME,
          }],
          operationType: wantAgent.OperationType.START_ABILITY,
          requestCode: KEEP_ALIVE_REQUEST_CODE,
        };
        const agent = await wantAgent.getWantAgent(info);
        const task = await backgroundTaskManager.startBackgroundRunning(
          context,
          ['dataTransfer'],
          agent,
        );
        if (!this.backgroundTask) {
          await backgroundTaskManager.stopBackgroundRunning(context);
          return;
        }
        this.taskState = 'active';
        this.backgroundTaskNotification = task;
        this.keepAliveAgent = agent;
        this.keepAliveProgress = 0;
        this.publishBackgroundProgress();
        this.keepAliveTimer = setInterval(() => {
          this.keepAliveProgress = (this.keepAliveProgress + 1) % 100;
          this.publishBackgroundProgress();
          this._controller?.healthCheck();
        }, 4 * 60 * 1000);
        this.log('VPN background task started');
      } catch (error) {
        this.backgroundTask = false;
        this.log(`Unable to start the VPN background task: ${stringifyError(error)}`);
      }
    })();
  }

  stopBackgroundTask(): void {
    if (!this.backgroundTask) {
      return;
    }
    this.clearBackgroundTaskState();
    this.taskState = 'idle';
    const context = this.abilityContext;
    if (context === null) {
      return;
    }
    void backgroundTaskManager.stopBackgroundRunning(context).catch((error: Error) => {
      this.log(`Unable to stop the VPN background task: ${stringifyError(error)}`);
    });
  }

  private publishBackgroundProgress(): void {
    const task = this.backgroundTaskNotification;
    const agent = this.keepAliveAgent;
    if (!this.backgroundTask || task === null || agent === null) {
      return;
    }
    const title = 'FlClash';
    const text = 'VPN connected';
    void notificationManager.publish({
      id: task.notificationId,
      notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
      isAlertOnce: true,
      tapDismissed: false,
      wantAgent: agent,
      content: {
        notificationContentType:
          notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: {
          typeCode: 8,
          title,
          text,
        },
      },
      template: {
        name: 'downloadTemplate',
        data: {
          title,
          fileName: text,
          progressValue: this.keepAliveProgress,
        },
      },
    }).catch((error: Error) => {
      this.log(`Unable to update the VPN notification: ${stringifyError(error)}`);
    });
  }

  log(message: string): void {
    console.info(`[Service] ${message}`);
  }

  showToast(message: string): void {
    const bridge = this.bridge;
    if (bridge !== null) {
      bridge.showToast(message);
    }
  }

  emitObservation(observation: ServiceObservation): void {
    const bridge = this.bridge;
    if (bridge !== null) {
      bridge.emitObservation(observation);
    }
    const active = observation.settled && observation.run !== null && !observation.paused;
    if (active !== this.runActive) {
      this.runActive = active;
      if (active) {
        this.startUsageTimer();
      } else {
        this.stopUsageTimer();
        this.endRunUsage();
      }
    }
  }

  notifyStopped(revision: number, control: number): void {
    const bridge = this.bridge;
    if (bridge !== null) {
      bridge.notifyStopped(revision, control);
    }
  }

  loadStoredState(): SharedState {
    const path = `${this._filesDir}/${SHARED_STATE_FILE}`;
    try {
      const json = fs.readTextSync(path);
      const state = parseSharedState(json);
      if (state !== null) {
        return state;
      }
    } catch (error) {
      this.log(`Unable to load stored state: ${error}`);
    }
    return defaultSharedState();
  }

  storeState(json: string): void {
    const path = `${this._filesDir}/${SHARED_STATE_FILE}`;
    try {
      const file = fs.openSync(
        path,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC,
      );
      try {
        fs.writeSync(file.fd, json);
      } finally {
        fs.closeSync(file);
      }
    } catch (error) {
      this.log(`Unable to store shared state: ${error}`);
    }
  }

  endRunUsage(): void {
    const spool = this._spool;
    if (spool === null) {
      return;
    }
    spool.endRun().catch((error: Error) => {
      this.log(`Unable to collect usage: ${error.message}`);
    });
  }

  // ---------------------------------------------------------------- usage

  private startUsageTimer(): void {
    this.stopUsageTimer();
    const spool = this._spool;
    if (spool === null) {
      return;
    }
    spool.collect().catch((error: Error) => {
      this.log(`Unable to collect usage: ${error.message}`);
    });
    this.usageTimer = setInterval(() => {
      spool.collect().catch((error: Error) => {
        this.log(`Unable to collect usage: ${error.message}`);
      });
    }, USAGE_COLLECT_INTERVAL_MS);
  }

  private stopUsageTimer(): void {
    if (this.usageTimer !== 0) {
      clearInterval(this.usageTimer);
      this.usageTimer = 0;
    }
  }

  private handleUsageKept(): void {
    const bridge = this.bridge;
    if (bridge !== null) {
      bridge.onUsageKept();
    }
  }
}

export const serviceRuntime = new ServiceRuntime();
