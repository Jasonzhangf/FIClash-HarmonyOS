import VpnExtensionAbility from '@ohos.app.ability.VpnExtensionAbility';
import Want from '@ohos.app.ability.Want';
import { BusinessError } from '@ohos.base';
import preferences from '@ohos.data.preferences';
import rpc from '@ohos.rpc';
import vpnExtension from '@ohos.net.vpnExtension';
import {
  buildOhosVpnDnsServers,
  buildOhosVpnLinkAddresses,
  buildOhosVpnRoutes,
  OhosVpnAccessControl,
  resolveOhosTunMtu,
  resolveOhosVpnApplicationLists,
} from './vpn_config';
import { stringifyError } from '../plugins/error_utils';
import { resolveOhosBundleName } from '../plugins/vpn_identity';
import { encodeVpnFailure } from '../plugins/vpn_error';

interface NativeVpnBridge {
  connectVpnHost(socketPath: string): number;
  sendTunFd(connection: number, fd: number): boolean;
  sendVpnStatus(connection: number, state: string, message: string): boolean;
  waitProtectRequest(connection: number, timeoutMs: number): Promise<string>;
  replyProtect(connection: number, requestId: number, ok: boolean): boolean;
  closeFd(fd: number): void;
  closeVpnConnection(connection: number): void;
  lastError(): string;
}

const nativeBridge = loadNativeModule('libentry.so') as NativeVpnBridge;

const PROTECT_WAIT_MS = 1000;
const VPN_ID_STORE = 'flclash_vpn';
const VPN_ID_KEY = 'vpnId';
const VPN_EXISTS_CODE = 2203002;
// The UI process marks its binding want with this flag. The system pulls the extension up
// with that want when the host has already exited; such a pull-up must not create a tunnel.
const HOST_BINDING_MARK = 'flclashHostBinding';
const EXTENSION_DESCRIPTOR = 'flclash.vpn.extension';

interface VpnAbilityOptions {
  ipv6: boolean;
  dnsHijacking: boolean;
  mtu: number;
  accessControlProps: OhosVpnAccessControl;
  routes: Array<string>;
}

interface ProtectRequest {
  id?: number;
  fd?: number;
  closed?: boolean;
}

function getStringParam(want: Want, key: string, fallback: string): string {
  const params = want.parameters as Record<string, Object> | undefined;
  const value = params?.[key];
  return typeof value === 'string' && value.length > 0 ? value : fallback;
}

function parseOptions(json: string): VpnAbilityOptions {
  const fallback: VpnAbilityOptions = {
    ipv6: false,
    dnsHijacking: false,
    mtu: 0,
    accessControlProps: {
      enable: false,
      mode: 'acceptSelected',
      acceptList: [],
      rejectList: [],
    },
    routes: [],
  };
  if (json.length === 0) {
    return fallback;
  }
  let raw: Object;
  try {
    raw = JSON.parse(json) as Object;
  } catch (error) {
    return fallback;
  }
  if (raw == null || typeof raw !== 'object') {
    return fallback;
  }
  const record = raw as Record<string, Object>;
  const ipv6 = record['ipv6'];
  const dnsHijacking = record['dnsHijacking'];
  const mtu = record['mtu'];
  const access = record['accessControlProps'];
  const routes = record['routes'];
  let accessControl = fallback.accessControlProps;
  if (access != null && typeof access === 'object') {
    const accessRecord = access as Record<string, Object>;
    const enable = accessRecord['enable'];
    const mode = accessRecord['mode'];
    const acceptList = accessRecord['acceptList'];
    const rejectList = accessRecord['rejectList'];
    accessControl = {
      enable: typeof enable === 'boolean' ? enable : false,
      mode: typeof mode === 'string' ? mode : 'acceptSelected',
      acceptList: acceptList instanceof Array ? acceptList as Array<string> : [],
      rejectList: rejectList instanceof Array ? rejectList as Array<string> : [],
    };
  }
  return {
    ipv6: typeof ipv6 === 'boolean' ? ipv6 : false,
    dnsHijacking: typeof dnsHijacking === 'boolean' ? dnsHijacking : false,
    mtu: typeof mtu === 'number' ? mtu : 0,
    accessControlProps: accessControl,
    routes: routes instanceof Array ? routes as Array<string> : [],
  };
}

export default class FlClashVpnAbility extends VpnExtensionAbility {
  private vpnConnection: vpnExtension.VpnConnection | null = null;
  private hostConnection = 0;
  private protectLoopToken = 0;
  private bindingRemote: rpc.RemoteObject | null = null;
  private bindingPullUp = false;

  // The system calls onConnect/onDisconnect on the VPN extension even though the public
  // declaration of VpnExtensionAbility does not list them. Returning a real RemoteObject is
  // what makes the connection binding stick; returning undefined makes the system drop the
  // binding at once and the extension keeps its low process priority.
  onConnect(want: Want): rpc.RemoteObject {
    if (this.bindingPullUp) {
      return new rpc.RemoteObject(EXTENSION_DESCRIPTOR);
    }
    if (this.bindingRemote === null) {
      this.bindingRemote = new rpc.RemoteObject(EXTENSION_DESCRIPTOR);
    }
    console.info('[FlClashVpnAbility] host bound to the VPN extension');
    return this.bindingRemote;
  }

  onDisconnect(): void {
    this.bindingRemote = null;
    console.info('[FlClashVpnAbility] host unbound from the VPN extension');
  }

  private isHostBindingWant(want: Want): boolean {
    const params = want.parameters as Record<string, Object> | undefined;
    return params?.[HOST_BINDING_MARK] === '1';
  }

  private stopBindingPullUp(): void {
    const want: Want = {
      bundleName: resolveOhosBundleName(this.context.applicationInfo),
      abilityName: 'FlClashVpnAbility',
    };
    vpnExtension.stopVpnExtensionAbility(want).catch((error: BusinessError) => {
      console.warn(
        `[FlClashVpnAbility] unable to stop the binding pull-up: ${stringifyError(error)}`,
      );
    });
  }

  private async pumpProtectRequests(loopToken: number): Promise<void> {
    while (this.hostConnection !== 0 && this.protectLoopToken === loopToken) {
      const payload = await nativeBridge.waitProtectRequest(this.hostConnection, PROTECT_WAIT_MS);
      if (payload.length === 0) {
        continue;
      }
      let request: ProtectRequest;
      try {
        request = JSON.parse(payload) as ProtectRequest;
      } catch (error) {
        continue;
      }
      if (request.closed === true) {
        break;
      }
      const id = request.id ?? 0;
      const fd = request.fd ?? -1;
      if (fd < 0 || this.vpnConnection === null) {
        if (fd >= 0) {
          nativeBridge.closeFd(fd);
        }
        nativeBridge.replyProtect(this.hostConnection, id, false);
        continue;
      }
      let ok = false;
      try {
        await this.vpnConnection.protect(fd);
        ok = true;
      } catch (error) {
        console.warn(
          `[FlClashVpnAbility] protect fd=${fd} failed: ${stringifyError(error)}`,
        );
      } finally {
        nativeBridge.closeFd(fd);
      }
      nativeBridge.replyProtect(this.hostConnection, id, ok);
    }
  }

  async onCreate(want: Want): Promise<void> {
    if (this.isHostBindingWant(want)) {
      // The binding want only exists to hold the extension's process priority; a run is
      // always driven by startVpnExtensionAbility, whose want carries no such mark. Being
      // created from the binding want means the host is gone and the system pulled the
      // extension up, so no tunnel is created and no instance is recorded.
      this.bindingPullUp = true;
      console.info('[FlClashVpnAbility] binding pull-up without a host; stopping');
      this.stopBindingPullUp();
      return;
    }
    const socketPath = getStringParam(want, 'socketPath', '');
    const optionsJson = getStringParam(want, 'optionsJson', '');
    if (socketPath.length === 0) {
      throw new Error('missing socketPath for the VPN host');
    }
    const options = parseOptions(optionsJson);
    if (options.routes.length === 0) {
      throw new Error('missing VPN routes');
    }
    this.hostConnection = nativeBridge.connectVpnHost(socketPath);
    if (this.hostConnection === 0) {
      throw new Error(`unable to connect VPN host: ${nativeBridge.lastError()}`);
    }
    try {
      const vpnConnection = vpnExtension.createVpnConnection(this.context);
      this.vpnConnection = vpnConnection;
      const protectLoopToken = ++this.protectLoopToken;
      const applications = resolveOhosVpnApplicationLists(
        resolveOhosBundleName(this.context.applicationInfo),
        options.accessControlProps,
      );
      const dnsServers = buildOhosVpnDnsServers(options.ipv6);
      const config: vpnExtension.VpnConfig = {
        addresses: buildOhosVpnLinkAddresses(options.ipv6),
        routes: buildOhosVpnRoutes(options.routes, options.ipv6),
        dnsAddresses: dnsServers,
        mtu: resolveOhosTunMtu(options.mtu),
        isIPv4Accepted: true,
        isIPv6Accepted: options.ipv6,
        isInternal: false,
        isBlocking: false,
      };
      if (applications.trustedApplications !== undefined) {
        config.trustedApplications = applications.trustedApplications;
      }
      if (applications.blockedApplications !== undefined) {
        config.blockedApplications = applications.blockedApplications;
      }
      const fd = await vpnConnection.create(config);
      try {
        await vpnConnection.protectProcessNet();
      } catch (error) {
        console.warn(
          `[FlClashVpnAbility] protectProcessNet failed: ${stringifyError(error)}`,
        );
      }
      if (!nativeBridge.sendTunFd(this.hostConnection, fd)) {
        throw new Error('unable to pass the TUN descriptor to the app');
      }
      nativeBridge.sendVpnStatus(this.hostConnection, 'created', '');
      void this.pumpProtectRequests(protectLoopToken);
      console.info(`[FlClashVpnAbility] TUN created fd=${fd} ipv6=${options.ipv6}`);
    } catch (error) {
      nativeBridge.sendVpnStatus(this.hostConnection, 'failed', encodeVpnFailure(error));
      const vpnConnection = this.vpnConnection;
      if (vpnConnection !== null) {
        try {
          await vpnConnection.destroy();
        } catch (cleanupError) {
          console.warn(
            `[FlClashVpnAbility] destroy failed: ${stringifyError(cleanupError)}`,
          );
        }
      }
      this.vpnConnection = null;
      this.protectLoopToken += 1;
      nativeBridge.closeVpnConnection(this.hostConnection);
      this.hostConnection = 0;
      return Promise.reject(error);
    }
  }

  async onDestroy(): Promise<void> {
    this.protectLoopToken += 1;
    this.bindingRemote = null;
    const hostConnection = this.hostConnection;
    this.hostConnection = 0;
    if (hostConnection !== 0) {
      nativeBridge.closeVpnConnection(hostConnection);
    }
    const vpnConnection = this.vpnConnection;
    this.vpnConnection = null;
    if (vpnConnection !== null) {
      try {
        await vpnConnection.destroy();
      } catch (error) {
        console.warn(
          `[FlClashVpnAbility] destroy failed: ${stringifyError(error)}`,
        );
      }
    }
  }
}
