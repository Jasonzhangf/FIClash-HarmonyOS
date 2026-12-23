export interface AccessControlProps {
  enable: boolean;
  mode: string;
  acceptList: Array<string>;
  rejectList: Array<string>;
}

export interface VpnOptions {
  enable: boolean;
  port: number;
  ipv6: boolean;
  dnsHijacking: boolean;
  accessControlProps: AccessControlProps;
  allowBypass: boolean;
  systemProxy: boolean;
  bypassDomain: Array<string>;
  routes: Array<string>;
  mtu: number;
  congestionController: string;
}

export interface SharedState {
  setupParams: Object | null;
  vpnOptions: VpnOptions | null;
  startTip: string;
  stopTip: string;
  currentProfileName: string;
  stopText: string;
  onlyStatisticsProxy: boolean;
  showStopAction: boolean;
  mitm: boolean;
}

export interface RunId {
  generation: number;
  serial: number;
}

export interface RunObservation {
  options: VpnOptions;
  startedAt: number;
}

export interface ServiceObservation {
  seq: number;
  intent: number;
  wanted: boolean;
  paused: boolean;
  settled: boolean;
  owner: number | null;
  failure: string | null;
  failedControl: number | null;
  failedOperation: number | null;
  run: RunId | null;
  actual: RunObservation | null;
}

function readBoolean(record: Record<string, Object>, key: string, fallback: boolean): boolean {
  const value = record[key];
  return typeof value === 'boolean' ? value : fallback;
}

function readNumber(record: Record<string, Object>, key: string, fallback: number): number {
  const value = record[key];
  return typeof value === 'number' ? value : fallback;
}

function readString(record: Record<string, Object>, key: string, fallback: string): string {
  const value = record[key];
  return typeof value === 'string' ? value : fallback;
}

function readStringArray(record: Record<string, Object>, key: string): Array<string> {
  const value = record[key];
  if (!(value instanceof Array)) {
    return [];
  }
  const result: Array<string> = [];
  for (const item of value as Array<Object>) {
    if (typeof item === 'string') {
      result.push(item);
    }
  }
  return result;
}

function parseAccessControl(value: Object | null | undefined): AccessControlProps {
  if (value == null || typeof value !== 'object') {
    return { enable: false, mode: 'acceptSelected', acceptList: [], rejectList: [] };
  }
  const record = value as Record<string, Object>;
  return {
    enable: readBoolean(record, 'enable', false),
    mode: readString(record, 'mode', 'acceptSelected'),
    acceptList: readStringArray(record, 'acceptList'),
    rejectList: readStringArray(record, 'rejectList'),
  };
}

export function parseVpnOptions(value: Object | null | undefined): VpnOptions | null {
  if (value == null || typeof value !== 'object') {
    return null;
  }
  const record = value as Record<string, Object>;
  return {
    enable: readBoolean(record, 'enable', false),
    port: readNumber(record, 'port', 0),
    ipv6: readBoolean(record, 'ipv6', false),
    dnsHijacking: readBoolean(record, 'dnsHijacking', false),
    accessControlProps: parseAccessControl(record['accessControlProps']),
    allowBypass: readBoolean(record, 'allowBypass', false),
    systemProxy: readBoolean(record, 'systemProxy', false),
    bypassDomain: readStringArray(record, 'bypassDomain'),
    routes: readStringArray(record, 'routes'),
    mtu: readNumber(record, 'mtu', 0),
    congestionController: readString(record, 'congestionController', ''),
  };
}

export function parseSharedState(json: string): SharedState | null {
  let raw: Object;
  try {
    raw = JSON.parse(json) as Object;
  } catch (error) {
    return null;
  }
  if (raw == null || typeof raw !== 'object') {
    return null;
  }
  const record = raw as Record<string, Object>;
  const setup = record['setupParams'];
  const options = parseVpnOptions(record['vpnOptions']);
  return {
    setupParams: setup != null && typeof setup === 'object' ? setup : null,
    vpnOptions: options,
    startTip: readString(record, 'startTip', 'Starting VPN...'),
    stopTip: readString(record, 'stopTip', 'Stopping VPN...'),
    currentProfileName: readString(record, 'currentProfileName', 'FlClash'),
    stopText: readString(record, 'stopText', 'Stop'),
    onlyStatisticsProxy: readBoolean(record, 'onlyStatisticsProxy', false),
    showStopAction: readBoolean(record, 'showStopAction', true),
    mitm: readBoolean(record, 'mitm', false),
  };
}

export function defaultSharedState(): SharedState {
  return {
    setupParams: null,
    vpnOptions: null,
    startTip: 'Starting VPN...',
    stopTip: 'Stopping VPN...',
    currentProfileName: 'FlClash',
    stopText: 'Stop',
    onlyStatisticsProxy: false,
    showStopAction: true,
    mitm: false,
  };
}
