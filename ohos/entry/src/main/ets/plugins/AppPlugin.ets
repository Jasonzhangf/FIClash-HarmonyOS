import common from '@ohos.app.ability.common';
import Want from '@ohos.app.ability.Want';
import { bundleManager, UIAbility } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import connection from '@ohos.net.connection';
import deviceInfo from '@ohos.deviceInfo';
import pasteboard from '@ohos.pasteboard';
import promptAction from '@ohos.promptAction';
import request from '@ohos.request';
import {
  AbilityPluginBinding,
  Any,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { stringifyError } from './error_utils';

interface NetworkState {
  wifi: boolean;
  vpn: boolean;
}

interface CaLocation {
  user: boolean;
  system: boolean;
  root: boolean;
}

interface DownloadEntry {
  task: request.DownloadTask;
  received: number;
  total: number;
  status: number;
  reason: number;
}

interface InstalledPackage {
  packageName: string;
  label: string;
  system: boolean;
  internet: boolean;
  lastUpdateTime: number;
}

const BOOT_RESTORE_FILE = 'flclash-boot-restore';
const DOWNLOAD_SUCCESSFUL = 8;
const DOWNLOAD_FAILED = 16;

export default class AppPlugin implements FlutterPlugin, MethodCallHandler {
  private static pendingLinks: Array<string> = [];
  private static appLinkListenerReady = false;
  private static activeChannel: MethodChannel | null = null;
  private static pendingLinkDeliveryInFlight = false;
  private static pendingLinkInFlightValue = '';
  private static pendingLinkDeliveryId = 0;
  private static lastFilePickerState = '';

  private pluginBinding: FlutterPluginBinding | null = null;
  private abilityBinding: AbilityPluginBinding | null = null;
  private ability: UIAbility | null = null;
  private applicationContext: common.Context | null = null;
  private channel: MethodChannel | null = null;
  private networkConnection: connection.NetConnection | null = null;
  private networkWatching = false;
  private lastNetworkState: NetworkState | null = null;
  private downloads: Map<number, DownloadEntry> = new Map();
  private nextDownloadId = 1;
  private packageCache: Map<string, InstalledPackage> = new Map();

  getUniqueClassName(): string {
    return 'AppPlugin';
  }

  // ---------------------------------------------------------------- app links

  static setLastFilePickerState(state: string): void {
    AppPlugin.lastFilePickerState = state;
    console.info(`[AppPlugin] filePickerState=${state}`);
  }

  static getLastFilePickerState(): string {
    return AppPlugin.lastFilePickerState;
  }

  static setPendingLink(link: string): void {
    if (link.length === 0) {
      return;
    }
    AppPlugin.pendingLinks.push(link);
    AppPlugin.deliverPendingLinkIfReady();
  }

  static setPendingLinkFromWant(want: Want | undefined): void {
    const uri = (want?.uri as string | undefined) ?? '';
    if (uri.length > 0) {
      AppPlugin.setPendingLink(uri);
    }
  }

  private static deliverPendingLinkIfReady(): void {
    if (AppPlugin.pendingLinks.length === 0 || !AppPlugin.appLinkListenerReady ||
      AppPlugin.activeChannel === null || AppPlugin.pendingLinkDeliveryInFlight) {
      return;
    }
    const link = AppPlugin.pendingLinks[0];
    const deliveryId = AppPlugin.pendingLinkDeliveryId + 1;
    AppPlugin.pendingLinkDeliveryId = deliveryId;
    AppPlugin.pendingLinkDeliveryInFlight = true;
    AppPlugin.pendingLinkInFlightValue = link;
    AppPlugin.activeChannel.invokeMethod('appLink', link, {
      success: () => {
        if (AppPlugin.pendingLinkDeliveryId !== deliveryId) {
          return;
        }
        AppPlugin.pendingLinkDeliveryInFlight = false;
        AppPlugin.pendingLinkInFlightValue = '';
        if (AppPlugin.pendingLinks.length > 0 && AppPlugin.pendingLinks[0] === link) {
          AppPlugin.pendingLinks.shift();
        }
        if (AppPlugin.pendingLinks.length > 0) {
          AppPlugin.deliverPendingLinkIfReady();
        }
      },
      error: (code: string, message: string, details: Any) => {
        if (AppPlugin.pendingLinkDeliveryId !== deliveryId) {
          return;
        }
        AppPlugin.pendingLinkDeliveryInFlight = false;
        AppPlugin.pendingLinkInFlightValue = '';
        console.warn(
          `[AppPlugin] appLink delivery failed code=${code} message=${message} details=${stringifyError(details)}`,
        );
      },
      notImplemented: () => {
        if (AppPlugin.pendingLinkDeliveryId !== deliveryId) {
          return;
        }
        AppPlugin.pendingLinkDeliveryInFlight = false;
        AppPlugin.pendingLinkInFlightValue = '';
        console.warn('[AppPlugin] appLink delivery not implemented by Flutter');
      },
    });
  }

  private consumePendingLink(): string {
    if (AppPlugin.pendingLinkDeliveryInFlight &&
      AppPlugin.pendingLinkInFlightValue.length > 0 &&
      AppPlugin.pendingLinks.length > 0 &&
      AppPlugin.pendingLinks[0] === AppPlugin.pendingLinkInFlightValue) {
      return '';
    }
    return AppPlugin.pendingLinks.shift() ?? '';
  }

  // ---------------------------------------------------------------- lifecycle

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.pluginBinding = binding;
    this.applicationContext = binding.getApplicationContext();
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.abilityBinding = binding;
    this.ability = binding.getAbility();
    this.applicationContext = this.ability.context;
    this.channel = new MethodChannel(
      this.pluginBinding!.getBinaryMessenger(),
      'com.follow.clash/app',
    );
    AppPlugin.activeChannel = this.channel;
    this.channel.setMethodCallHandler(this);
    AppPlugin.deliverPendingLinkIfReady();
  }

  onDetachedFromAbility(): void {
    this.stopNetworkWatch();
    const detachedChannel = this.channel;
    if (this.channel !== null) {
      this.channel.setMethodCallHandler(null);
      this.channel = null;
    }
    AppPlugin.pendingLinkDeliveryInFlight = false;
    AppPlugin.pendingLinkInFlightValue = '';
    AppPlugin.appLinkListenerReady = false;
    AppPlugin.pendingLinkDeliveryId += 1;
    this.abilityBinding = null;
    this.ability = null;
    if (AppPlugin.activeChannel === detachedChannel) {
      AppPlugin.activeChannel = null;
    }
    this.applicationContext = this.pluginBinding?.getApplicationContext() ?? null;
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.onDetachedFromAbility();
    this.pluginBinding = null;
    this.applicationContext = null;
  }

  // ---------------------------------------------------------------- channel

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'getAppPaths':
        this.getAppPaths(result);
        break;
      case 'getDeviceInfo':
        this.getDeviceInfo(result);
        break;
      case 'getDeviceNames':
        this.getDeviceNames(result);
        break;
      case 'consumePendingLink':
        result.success(this.consumePendingLink());
        break;
      case 'updateAppLinkListenerReady': {
        AppPlugin.appLinkListenerReady = call.args === true;
        if (AppPlugin.appLinkListenerReady) {
          AppPlugin.deliverPendingLinkIfReady();
        }
        result.success(true);
        break;
      }
      case 'exitApp':
        this.exitApp(result);
        break;
      case 'moveTaskToBack':
        this.moveTaskToBack(result);
        break;
      case 'openExternalUrl':
        this.openExternalUrl(call, result);
        break;
      case 'watchNetwork':
        this.setNetworkWatching(call.args === true);
        result.success(true);
        break;
      case 'tip':
        this.tip(call, result);
        break;
      case 'initShortcuts':
        result.success(true);
        break;
      case 'updateExcludeFromRecents':
        result.success(true);
        break;
      case 'isBootRestoreEnabled':
        result.success(this.isBootRestoreEnabled());
        break;
      case 'setBootRestore':
        this.setBootRestore(call, result);
        break;
      case 'extractAsset':
        this.extractAsset(call, result);
        break;
      case 'getPackages':
        this.getPackages(result);
        break;
      case 'getChinaPackageNames':
        result.success('[]');
        break;
      case 'isInstalledAppsPermissionGranted':
        result.success(this.isInstalledAppsPermissionGranted());
        break;
      case 'requestInstalledAppsPermission':
        this.requestInstalledAppsPermission(result);
        break;
      case 'requestLocalNetworkPermission':
        result.success(true);
        break;
      case 'getPackageLabel':
        this.getPackageLabel(call, result);
        break;
      case 'openAppSettings':
        result.success(false);
        break;
      case 'openCertificateSettings':
        result.success(false);
        break;
      case 'installPackage':
        result.success(null);
        break;
      case 'getLastExitInfo':
        result.success(null);
        break;
      case 'hasRootAccess':
        result.success(false);
        break;
      case 'locateCaCertificate': {
        const location: CaLocation = { user: false, system: false, root: false };
        result.success(location);
        break;
      }
      case 'installCaCertificateWithRoot':
        result.success(null);
        break;
      case 'removeCaCertificateWithRoot':
        result.success(false);
        break;
      case 'installCaCertificate':
        result.success(null);
        break;
      case 'getPackageIcon':
        result.success(null);
        break;
      case 'enqueueDownload':
        this.enqueueDownload(call, result);
        break;
      case 'queryDownload':
        this.queryDownload(call, result);
        break;
      case 'clearDownloads':
        this.clearDownloads(result);
        break;
      case 'setClipboardText':
        this.setClipboardText(call, result);
        break;
      case 'getClipboardText':
        this.getClipboardText(result);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private getAppPaths(result: MethodResult): void {
    const context = this.applicationContext;
    if (context === null) {
      result.error('NO_CONTEXT', 'Application context unavailable', null);
      return;
    }
    result.success({
      filesDir: context.filesDir,
      cacheDir: context.cacheDir,
      tempDir: context.tempDir,
      bundleCodeDir: context.bundleCodeDir,
      codePath: context.applicationInfo.codePath,
      nativeLibraryPath: context.applicationInfo.nativeLibraryPath,
    });
  }

  private getDeviceInfo(result: MethodResult): void {
    result.success({
      sdkInt: deviceInfo.sdkApiVersion,
      isTelevision: deviceInfo.deviceType === 'tv',
    });
  }

  private getDeviceNames(result: MethodResult): void {
    const name = deviceInfo.marketName.length > 0
      ? deviceInfo.marketName
      : deviceInfo.productModel;
    result.success([name]);
  }

  private exitApp(result: MethodResult): void {
    const abilityContext = this.ability?.context;
    if (abilityContext === undefined) {
      result.error('NO_ABILITY_CONTEXT', 'UI ability context unavailable', null);
      return;
    }
    void (async () => {
      try {
        await abilityContext.terminateSelf();
        result.success(true);
      } catch (error) {
        console.error(`[AppPlugin] exitApp failed error=${stringifyError(error)}`);
        result.success(false);
      }
    })();
  }

  private moveTaskToBack(result: MethodResult): void {
    const abilityContext = this.ability?.context;
    if (abilityContext === undefined) {
      result.error('NO_ABILITY_CONTEXT', 'UI ability context unavailable', null);
      return;
    }
    void (async () => {
      try {
        await abilityContext.moveAbilityToBackground();
        result.success(true);
      } catch (error) {
        console.error(`[AppPlugin] moveTaskToBack failed error=${stringifyError(error)}`);
        result.success(false);
      }
    })();
  }

  private openExternalUrl(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, string> | null;
    const url = args?.get('url') ?? '';
    const abilityContext = this.ability?.context;
    if (abilityContext === undefined) {
      result.error('NO_ABILITY_CONTEXT', 'UI ability context unavailable', null);
      return;
    }
    if (url.length === 0) {
      result.error('INVALID_URL', 'URL is required', null);
      return;
    }
    void (async () => {
      try {
        const want: Want = {
          action: 'ohos.want.action.viewData',
          uri: url,
          entities: ['entity.system.browsable'],
        };
        await abilityContext.startAbility(want);
        result.success(true);
      } catch (error) {
        console.error(`[AppPlugin] openExternalUrl failed url=${url} error=${stringifyError(error)}`);
        result.success(false);
      }
    })();
  }

  private tip(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, string> | null;
    const message = args?.get('message') ?? '';
    if (message.length === 0) {
      result.success(true);
      return;
    }
    try {
      promptAction.showToast({ message: message });
      result.success(true);
    } catch (error) {
      console.warn(`[AppPlugin] tip failed error=${stringifyError(error)}`);
      result.success(false);
    }
  }

  private getPackageLabel(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, string> | null;
    const packageName = args?.get('packageName') ?? '';
    result.success(this.packageCache.get(packageName)?.label ?? '');
  }

  // Enumeration of other bundles is a system application API; on a normal application
  // the only bundle that can be read is this one, so there is no permission to grant.
  private isInstalledAppsPermissionGranted(): boolean {
    return true;
  }

  private requestInstalledAppsPermission(result: MethodResult): void {
    result.success(true);
  }

  private getPackages(result: MethodResult): void {
    void (async () => {
      try {
        const packages = await this.loadInstalledPackages();
        result.success(JSON.stringify(packages));
      } catch (error) {
        console.warn(`[AppPlugin] getPackages failed error=${stringifyError(error)}`);
        result.success('[]');
      }
    })();
  }

  // API 24's public bundleManager has no installed-app enumeration; the legacy bundle
  // module's getAllBundleInfo/getAllApplicationInfo need GET_BUNDLE_INFO_PRIVILEGED
  // (system_basic), which a normal application cannot hold. Only this bundle can be
  // read, so nothing else is listed; the self entry stays for getPackageLabel.
  private async loadInstalledPackages(): Promise<Array<InstalledPackage>> {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT |
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION |
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_REQUESTED_PERMISSION,
    );
    const appInfo = info.appInfo;
    const label = appInfo?.label ?? '';
    const permissions = (info.reqPermissionDetails ?? []).map(
      (permission: bundleManager.ReqPermissionDetail) => permission.name,
    );
    const entry: InstalledPackage = {
      packageName: info.name,
      label: label.length > 0 ? label : info.name,
      system: appInfo?.systemApp ?? false,
      internet: permissions.includes('ohos.permission.INTERNET'),
      lastUpdateTime: info.updateTime > 0 ? info.updateTime : info.installTime,
    };
    this.packageCache = new Map([[entry.packageName, entry]]);
    return [entry];
  }

  private extractAsset(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, string> | null;
    const asset = args?.get('asset') ?? '';
    const path = args?.get('path') ?? '';
    const context = this.applicationContext;
    if (context === null || asset.length === 0 || path.length === 0) {
      result.error('INVALID_ARGUMENT', 'Asset and path are required', null);
      return;
    }
    void (async () => {
      try {
        const content = await context.resourceManager.getRawFileContent(`flutter_assets/${asset}`);
        const file = fs.openSync(
          path,
          fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC,
        );
        try {
          fs.writeSync(file.fd, content.buffer);
        } finally {
          fs.closeSync(file);
        }
        result.success(true);
      } catch (error) {
        console.error(`[AppPlugin] extractAsset failed asset=${asset} error=${stringifyError(error)}`);
        result.error('ASSET', stringifyError(error), null);
      }
    })();
  }

  private bootRestorePath(): string {
    const context = this.applicationContext;
    return context === null ? '' : `${context.filesDir}/${BOOT_RESTORE_FILE}`;
  }

  private isBootRestoreEnabled(): boolean {
    const path = this.bootRestorePath();
    if (path.length === 0) {
      return false;
    }
    try {
      return fs.readTextSync(path) === 'true';
    } catch (error) {
      return false;
    }
  }

  private setBootRestore(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, Object> | null;
    const enabled = args?.get('enabled') === true;
    const path = this.bootRestorePath();
    if (path.length === 0) {
      result.success(false);
      return;
    }
    try {
      const file = fs.openSync(
        path,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC,
      );
      try {
        fs.writeSync(file.fd, enabled ? 'true' : 'false');
      } finally {
        fs.closeSync(file);
      }
      result.success(true);
    } catch (error) {
      console.error(`[AppPlugin] setBootRestore failed error=${stringifyError(error)}`);
      result.success(false);
    }
  }

  // ---------------------------------------------------------------- network

  private setNetworkWatching(on: boolean): void {
    if (on === this.networkWatching) {
      return;
    }
    if (!on) {
      this.stopNetworkWatch();
      return;
    }
    const net = connection.createNetConnection();
    this.networkConnection = net;
    this.networkWatching = true;
    net.register((error) => {
      if (error) {
        console.warn(`[AppPlugin] network register failed: ${error.message}`);
      }
    });
    net.on('netAvailable', () => {
      this.emitDefaultNetworkState();
    });
    net.on('netLost', () => {
      this.emitDefaultNetworkState();
    });
    net.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
      this.emitNetworkStateFromBearers(info.netCap.bearerTypes);
    });
    this.emitDefaultNetworkState();
  }

  private stopNetworkWatch(): void {
    this.networkWatching = false;
    this.lastNetworkState = null;
    const net = this.networkConnection;
    this.networkConnection = null;
    if (net !== null) {
      try {
        net.unregister(() => {});
      } catch (error) {
        console.warn(`[AppPlugin] network unregister failed: ${stringifyError(error)}`);
      }
    }
  }

  private emitDefaultNetworkState(): void {
    try {
      const handle = connection.getDefaultNetSync();
      const capabilities = connection.getNetCapabilitiesSync(handle);
      this.emitNetworkStateFromBearers(capabilities.bearerTypes);
    } catch (error) {
      this.emitNetworkState(false, false);
    }
  }

  private emitNetworkStateFromBearers(bearers: Array<connection.NetBearType>): void {
    let wifi = false;
    let vpn = false;
    for (const bearer of bearers) {
      if (bearer === connection.NetBearType.BEARER_WIFI) {
        wifi = true;
      }
      if (bearer === connection.NetBearType.BEARER_VPN) {
        vpn = true;
      }
    }
    this.emitNetworkState(wifi, vpn);
  }

  private emitNetworkState(wifi: boolean, vpn: boolean): void {
    const previous = this.lastNetworkState;
    if (previous !== null && previous.wifi === wifi && previous.vpn === vpn) {
      return;
    }
    this.lastNetworkState = { wifi: wifi, vpn: vpn };
    const channel = this.channel;
    if (channel !== null) {
      channel.invokeMethod('networkChanged', { wifi: wifi, vpn: vpn });
    }
  }

  // ---------------------------------------------------------------- downloads

  private enqueueDownload(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, string> | null;
    const url = args?.get('url') ?? '';
    const path = args?.get('path') ?? '';
    const userAgent = args?.get('userAgent') ?? '';
    const context = this.applicationContext;
    if (context === null || url.length === 0 || path.length === 0) {
      result.error('INVALID_ARGUMENT', 'URL and path are required', null);
      return;
    }
    const id = this.nextDownloadId++;
    const header: Record<string, string> = {};
    if (userAgent.length > 0) {
      header['User-Agent'] = userAgent;
    }
    const config: request.DownloadConfig = {
      url: url,
      filePath: path,
      header: header,
    };
    void (async () => {
      try {
        const task = await request.downloadFile(context, config);
        const entry: DownloadEntry = {
          task: task,
          received: 0,
          total: 0,
          status: 0,
          reason: 0,
        };
        task.on('progress', (received: number, total: number) => {
          entry.received = received;
          entry.total = total;
        });
        task.on('complete', () => {
          entry.status = DOWNLOAD_SUCCESSFUL;
        });
        task.on('fail', (code: number) => {
          entry.status = DOWNLOAD_FAILED;
          entry.reason = code;
        });
        this.downloads.set(id, entry);
        result.success(id);
      } catch (error) {
        console.error(`[AppPlugin] enqueueDownload failed url=${url} error=${stringifyError(error)}`);
        result.error('DOWNLOAD', stringifyError(error), null);
      }
    })();
  }

  private queryDownload(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, number> | null;
    const id = args?.get('id') ?? -1;
    const entry = this.downloads.get(id);
    if (entry === undefined) {
      result.success(null);
      return;
    }
    result.success({
      received: entry.received,
      total: entry.total,
      status: entry.status,
      reason: entry.status === DOWNLOAD_FAILED ? entry.reason : null,
    });
  }

  private clearDownloads(result: MethodResult): void {
    const entries = Array.from(this.downloads.values());
    this.downloads.clear();
    void (async () => {
      for (const entry of entries) {
        try {
          await entry.task.delete();
        } catch (error) {
          console.warn(`[AppPlugin] clearDownloads failed error=${stringifyError(error)}`);
        }
      }
      result.success(true);
    })();
  }

  // ---------------------------------------------------------------- clipboard

  private setClipboardText(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, string> | null;
    const text = args?.get('text') ?? '';
    void (async () => {
      try {
        const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
        await pasteboard.getSystemPasteboard().setData(data);
        result.success(true);
      } catch (error) {
        console.error(`[AppPlugin] setClipboardText failed error=${stringifyError(error)}`);
        result.success(false);
      }
    })();
  }

  private getClipboardText(result: MethodResult): void {
    void (async () => {
      try {
        const data = await pasteboard.getSystemPasteboard().getData();
        result.success(data.getPrimaryText());
      } catch (error) {
        console.error(`[AppPlugin] getClipboardText failed error=${stringifyError(error)}`);
        result.success('');
      }
    })();
  }
}
