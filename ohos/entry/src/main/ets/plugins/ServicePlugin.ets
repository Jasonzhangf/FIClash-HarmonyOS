import common from '@ohos.app.ability.common';
import deviceInfo from '@ohos.deviceInfo';
import promptAction from '@ohos.promptAction';
import {
  AbilityPluginBinding,
  Any,
  EventChannel,
  EventSink,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { ServiceObservation, SharedState } from './service_models';
import { nativeBridge } from './service_rpc';
import { RuntimeBridge, serviceRuntime } from './service_runtime';
import { stringifyError } from './error_utils';

const SERVICE_CHANNEL = 'com.follow.clash/service';
const OBSERVATION_CHANNEL = 'com.follow.clash/service/observation';

export default class ServicePlugin implements FlutterPlugin, MethodCallHandler, RuntimeBridge {
  private pluginBinding: FlutterPluginBinding | null = null;
  private abilityBinding: AbilityPluginBinding | null = null;
  private applicationContext: common.Context | null = null;
  private channel: MethodChannel | null = null;
  private observationChannel: EventChannel | null = null;
  private observationSink: EventSink | null = null;
  private listenerId: number | null = null;
  private seen = 0;
  private vpnPumpToken = 0;
  private pumpCounter = 0;

  getUniqueClassName(): string {
    return 'ServicePlugin';
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.pluginBinding = binding;
    this.applicationContext = binding.getApplicationContext();
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.abilityBinding = binding;
    const context = binding.getAbility().context;
    this.applicationContext = context;
    serviceRuntime.ensure(context.filesDir, deviceInfo.sdkApiVersion, this);
    serviceRuntime.setAbilityContext(context);
    this.channel = new MethodChannel(
      this.pluginBinding!.getBinaryMessenger(),
      SERVICE_CHANNEL,
    );
    this.channel.setMethodCallHandler(this);
    this.observationChannel = new EventChannel(
      this.pluginBinding!.getBinaryMessenger(),
      OBSERVATION_CHANNEL,
    );
    this.observationChannel.setStreamHandler({
      onListen: (arguments_: Any, events: EventSink): void => {
        this.listenerId = arguments_ as number;
        this.observationSink = events;
        serviceRuntime.controller.setListener(this.listenerId);
        serviceRuntime.controller.refresh();
      },
      onCancel: (arguments_: Any): void => {
        if (arguments_ === null || arguments_ === undefined ||
          (this.listenerId !== null && arguments_ === this.listenerId)) {
          this.listenerId = null;
          this.observationSink = null;
          serviceRuntime.controller.setListener(null);
        }
      },
    });
    this.startVpnEventPump();
  }

  onDetachedFromAbility(): void {
    this.vpnPumpToken = 0;
    serviceRuntime.detachBridge(this);
    const channel = this.channel;
    if (channel !== null) {
      channel.setMethodCallHandler(null);
      this.channel = null;
    }
    const observationChannel = this.observationChannel;
    if (observationChannel !== null) {
      observationChannel.setStreamHandler(null);
      this.observationChannel = null;
    }
    this.observationSink = null;
    this.listenerId = null;
    this.abilityBinding = null;
    this.applicationContext = this.pluginBinding?.getApplicationContext() ?? null;
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.onDetachedFromAbility();
    this.pluginBinding = null;
    this.applicationContext = null;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    const controller = serviceRuntime.controller;
    switch (call.method) {
      case 'init':
        this.initialize(result);
        break;
      case 'session':
        result.success(null);
        break;
      case 'syncState': {
        const json = call.args as string;
        const error = controller.syncState(json);
        if (error.length === 0) {
          serviceRuntime.storeState(json);
        }
        result.success(error);
        break;
      }
      case 'start':
        controller.finish(this.revision(call), true);
        result.success(null);
        break;
      case 'cancel':
        controller.finish(this.revision(call), false);
        result.success(null);
        break;
      case 'restart': {
        const revision = this.revision(call);
        const expected = call.argument('expected') as number;
        const generation = call.argument('generation') as number;
        const serial = call.argument('serial') as number;
        controller.restart(revision, expected, { generation, serial }).then(
          (restarted: boolean) => result.success(restarted ? 0 : null),
          (error: Error) => result.error('SERVICE', error.message, null),
        );
        break;
      }
      case 'restore': {
        const revision = this.revision(call);
        const autoRun = call.argument('autoRun') === true;
        controller.restore(revision, autoRun).then(
          (time: number | null) => result.success(time),
          (error: Error) => result.error('SERVICE', error.message, null),
        );
        break;
      }
      case 'stop':
        controller.requestStop(null).then(
          (taken: boolean) => result.success(taken ? 0 : null),
          (error: Error) => result.error('SERVICE', error.message, null),
        );
        break;
      case 'rollback': {
        const expected = call.argument('expected') as number;
        controller.requestStop(expected).then(
          (taken: boolean) => result.success(taken ? 0 : null),
          (error: Error) => result.error('SERVICE', error.message, null),
        );
        break;
      }
      case 'claim':
        controller.claimStart(this.revision(call));
        result.success(0);
        break;
      case 'take':
        result.success(controller.take(this.revision(call)) ? 0 : null);
        break;
      case 'pause': {
        const expected = call.argument('expected') as number;
        result.success(controller.pause(this.revision(call), expected) ? 0 : null);
        break;
      }
      case 'resume': {
        const expected = call.argument('expected') as number;
        result.success(controller.resume(this.revision(call), expected) ? 0 : null);
        break;
      }
      case 'setUsageRecording':
        this.setUsageRecording(call, result);
        break;
      case 'collectUsage':
        serviceRuntime.spool.collect().then(
          () => result.success(null),
          (error: Error) => result.error('USAGE_SPOOL', error.message, null),
        );
        break;
      case 'listUsage':
        serviceRuntime.spool.kept().then(
          (names: Array<string>) => result.success(names),
          (error: Error) => result.error('USAGE_SPOOL', error.message, null),
        );
        break;
      case 'readUsage':
        serviceRuntime.spool.read(call.args as string).then(
          (content: string) => result.success(content),
          (error: Error) => result.error('USAGE_SPOOL', error.message, null),
        );
        break;
      case 'dropUsage':
        serviceRuntime.spool.discard(call.args as string).then(
          () => result.success(null),
          (error: Error) => result.error('USAGE_SPOOL', error.message, null),
        );
        break;
      case 'clearUsage':
        serviceRuntime.spool.clear().then(
          () => result.success(null),
          (error: Error) => result.error('USAGE_SPOOL', error.message, null),
        );
        break;
      default:
        result.notImplemented();
        break;
    }
    const revisionMethods: Array<string> = [
      'start', 'cancel', 'restart', 'restore', 'stop', 'rollback',
      'claim', 'take', 'pause', 'resume',
    ];
    if (revisionMethods.indexOf(call.method) >= 0) {
      const revision = call.argument('revision') as number;
      if (revision > this.seen) {
        this.seen = revision;
        controller.refresh();
      }
    }
  }

  private revision(call: MethodCall): number {
    return call.argument('revision') as number;
  }

  private initialize(result: MethodResult): void {
    void (async () => {
      try {
        const started = nativeBridge.startCore();
        if (started !== 0) {
          result.success(nativeBridge.lastError());
          return;
        }
        if (!nativeBridge.setPlatformHost(true)) {
          result.success(nativeBridge.lastError());
          return;
        }
        if (!serviceRuntime.startHost()) {
          result.success(nativeBridge.lastError());
          return;
        }
        if (!serviceRuntime.rpc.open()) {
          result.success(nativeBridge.lastError());
          return;
        }
        const helloError = await serviceRuntime.rpc.hello();
        if (helloError.length > 0) {
          serviceRuntime.rpc.close();
          result.success(helloError);
          return;
        }
        result.success('');
      } catch (error) {
        result.success(stringifyError(error));
      }
    })();
  }

  private setUsageRecording(call: MethodCall, result: MethodResult): void {
    const on = call.args as boolean;
    if (typeof on !== 'boolean') {
      result.error('INVALID_ARGUMENT', 'The recording switch is a boolean', null);
      return;
    }
    void (async () => {
      try {
        const done = serviceRuntime.spool.accept(on);
        await serviceRuntime.spool.applySwitches();
        await done;
        result.success(null);
      } catch (error) {
        result.error('USAGE_SPOOL', stringifyError(error), null);
      }
    })();
  }

  private startVpnEventPump(): void {
    if (this.vpnPumpToken !== 0) {
      return;
    }
    const token = ++this.pumpCounter;
    this.vpnPumpToken = token;
    void (async () => {
      while (this.vpnPumpToken === token) {
        try {
          const payload = await nativeBridge.waitVpnEvent(2000);
          if (payload.length > 0) {
            serviceRuntime.controller.onVpnEvent(payload);
          }
        } catch (error) {
          console.warn(`[ServicePlugin] VPN event pump failed: ${stringifyError(error)}`);
          break;
        }
      }
    })();
  }

  // ---------------------------------------------------------------- RuntimeBridge

  emitObservation(observation: ServiceObservation): void {
    const sink = this.observationSink;
    const listener = this.listenerId;
    if (sink === null || listener === null) {
      return;
    }
    sink.success({
      listener: listener,
      seen: this.seen,
      snapshot: JSON.stringify(observation),
    });
  }

  notifyStopped(revision: number, control: number): void {
    const channel = this.channel;
    if (channel !== null) {
      channel.invokeMethod('stopped', { revision: revision, control: control });
    }
  }

  showToast(message: string): void {
    try {
      promptAction.showToast({ message: message });
    } catch (error) {
      console.warn(`[ServicePlugin] showToast failed: ${stringifyError(error)}`);
    }
  }

  onUsageKept(): void {
    const channel = this.channel;
    if (channel !== null) {
      channel.invokeMethod('usageKept', null);
    }
  }
}
