export interface OhosVpnApplicationLists {
  trustedApplications?: Array<string>;
  blockedApplications?: Array<string>;
}

export interface OhosVpnAccessControl {
  enable: boolean;
  mode: string;
  acceptList: Array<string>;
  rejectList: Array<string>;
}

export interface OhosVpnAddress {
  address: string;
  family: number;
}

export interface OhosVpnLinkAddress {
  address: OhosVpnAddress;
  prefixLength: number;
}

export const OHOS_VPN_IPV4_ADDRESS = '172.19.0.1';
export const OHOS_VPN_IPV4_PREFIX = 30;
export const OHOS_VPN_IPV6_ADDRESS = 'fdfe:dcba:9876::1';
export const OHOS_VPN_IPV6_PREFIX = 126;
export const OHOS_VPN_DNS4 = '172.19.0.2';
export const OHOS_VPN_DNS6 = 'fdfe:dcba:9876::2';
export const OHOS_VPN_DEFAULT_MTU = 9000;
export const OHOS_VPN_MIN_MTU = 1280;
export const OHOS_VPN_MAX_MTU = 65535;

interface OhosVpnIpPrefix {
  address: OhosVpnAddress;
  prefixLength: number;
}

export interface OhosVpnRouteInfo {
  interface: string;
  destination: OhosVpnIpPrefix;
  gateway: OhosVpnAddress;
  hasGateway: boolean;
  isDefaultRoute: boolean;
  isExcludedRoute?: boolean;
}

const IPV4_FAMILY = 1;
const IPV6_FAMILY = 2;

const HUAWEI_BOOTSTRAP_EXCLUDED_ROUTES = [
  '139.9.98.98',
  '139.9.99.99',
];

// Huawei Browser resolves hosts through its own HTTPDNS service rather than the
// system resolver. The bootstrap servers above hand back a rotating pool of
// HTTPDNS edge servers (China Telecom / Huawei Cloud ranges). When those edge
// servers are routed into the tunnel they are reached via the foreign proxy
// node and never answer, so the browser stalls for ~10s per lookup and the page
// fails before any content connection is attempted. Excluding the HTTPDNS edge
// ranges keeps resolution on the local carrier network; the resulting content
// connections still traverse the tunnel and are corrected by the core sniffer.
const HUAWEI_HTTPDNS_EXCLUDED_CIDRS: Array<OhosVpnIpPrefix> = [
  // Huawei Cloud ranges (HTTPDNS bootstrap + edge).
  { address: { address: '139.9.0.0', family: IPV4_FAMILY }, prefixLength: 16 },
  { address: { address: '49.4.0.0', family: IPV4_FAMILY }, prefixLength: 16 },
  { address: { address: '121.36.0.0', family: IPV4_FAMILY }, prefixLength: 16 },
  // China Telecom Guangdong ranges that host the rotating HTTPDNS edge servers
  // (observed: 125.88.252.x, 119.147.50.x, 183.61.178.x).
  { address: { address: '125.88.0.0', family: IPV4_FAMILY }, prefixLength: 16 },
  { address: { address: '119.147.0.0', family: IPV4_FAMILY }, prefixLength: 16 },
  { address: { address: '183.61.0.0', family: IPV4_FAMILY }, prefixLength: 16 },
];

export function resolveOhosVpnApplicationLists(
  bundleName: string,
  accessControl?: OhosVpnAccessControl,
): OhosVpnApplicationLists {
  // Full-system VPN (no trustedApplications allowlist) mirrors the Android
  // VpnService model: all apps except FlClash itself route through the tunnel.
  // The split-tunnel allowlist kept the VPN from being assigned as the apps'
  // resolving network, so the advertised DNS never propagated and browser DNS
  // lookups bypassed the core. Routing everything restores the
  // Android-equivalent DNS propagation path.
  if (accessControl === undefined || !accessControl.enable) {
    return {
      blockedApplications: [bundleName],
    };
  }
  if (accessControl.mode === 'acceptSelected') {
    const trusted = accessControl.acceptList.slice();
    if (!trusted.includes(bundleName)) {
      trusted.push(bundleName);
    }
    return {
      trustedApplications: trusted,
    };
  }
  const blocked = accessControl.rejectList.slice();
  if (!blocked.includes(bundleName)) {
    blocked.push(bundleName);
  }
  return {
    blockedApplications: blocked,
  };
}

export function buildOhosVpnLinkAddresses(ipv6: boolean): Array<OhosVpnLinkAddress> {
  const addresses: Array<OhosVpnLinkAddress> = [
    {
      address: { address: OHOS_VPN_IPV4_ADDRESS, family: IPV4_FAMILY },
      prefixLength: OHOS_VPN_IPV4_PREFIX,
    },
  ];
  if (ipv6) {
    addresses.push({
      address: { address: OHOS_VPN_IPV6_ADDRESS, family: IPV6_FAMILY },
      prefixLength: OHOS_VPN_IPV6_PREFIX,
    });
  }
  return addresses;
}

export function buildOhosVpnDnsServers(ipv6: boolean): Array<string> {
  const servers = [OHOS_VPN_DNS4];
  if (ipv6) {
    servers.push(OHOS_VPN_DNS6);
  }
  return servers;
}

export function resolveOhosTunMtu(mtu: number): number {
  if (mtu <= 0) {
    return OHOS_VPN_DEFAULT_MTU;
  }
  return Math.min(OHOS_VPN_MAX_MTU, Math.max(OHOS_VPN_MIN_MTU, mtu));
}

function parseOhosRoutePrefix(route: string): OhosVpnIpPrefix {
  const parts = route.trim().split('/');
  if (parts.length !== 2) {
    throw new Error(`invalid VPN route: ${route}`);
  }
  const address = parts[0];
  const prefixLength = Number.parseInt(parts[1], 10);
  const isIpv6 = address.includes(':');
  if (
    address.length === 0 ||
    Number.isNaN(prefixLength) ||
    prefixLength < 0 ||
    prefixLength > (isIpv6 ? 128 : 32)
  ) {
    throw new Error(`invalid VPN route: ${route}`);
  }
  return {
    address: { address, family: isIpv6 ? IPV6_FAMILY : IPV4_FAMILY },
    prefixLength,
  };
}

export function buildOhosVpnRoutes(
  routes: Array<string>,
  ipv6: boolean,
): Array<OhosVpnRouteInfo> {
  const result: Array<OhosVpnRouteInfo> = [];
  for (const route of routes) {
    const destination = parseOhosRoutePrefix(route);
    if (destination.address.family === IPV6_FAMILY && !ipv6) {
      continue;
    }
    result.push({
      interface: '',
      destination,
      gateway: { address: '', family: destination.address.family },
      hasGateway: false,
      isDefaultRoute: destination.prefixLength === 0,
      isExcludedRoute: false,
    });
  }
  for (const address of HUAWEI_BOOTSTRAP_EXCLUDED_ROUTES) {
    result.push({
      interface: '',
      destination: {
        address: { address, family: IPV4_FAMILY },
        prefixLength: 32,
      },
      gateway: { address: '', family: IPV4_FAMILY },
      hasGateway: false,
      isDefaultRoute: false,
      isExcludedRoute: true,
    });
  }
  for (const destination of HUAWEI_HTTPDNS_EXCLUDED_CIDRS) {
    result.push({
      interface: '',
      destination,
      gateway: { address: '', family: IPV4_FAMILY },
      hasGateway: false,
      isDefaultRoute: false,
      isExcludedRoute: true,
    });
  }
  return result;
}
