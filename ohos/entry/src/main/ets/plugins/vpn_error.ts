interface VpnFailurePayload {
  vpnFailure: boolean;
  code?: number;
  message: string;
}

export class VpnFailure extends Error {
  readonly code?: number;

  constructor(message: string, code?: number) {
    super(message);
    this.code = code;
  }
}

export function isVpnPermissionError(error: Error): boolean {
  return (error as VpnFailure).code === 201;
}

export function encodeVpnFailure(error: Error): string {
  const payload: VpnFailurePayload = {
    vpnFailure: true,
    message: error.message,
  };
  const code = (error as VpnFailure).code;
  if (typeof code === 'number' && Number.isFinite(code)) {
    payload.code = code;
  }
  return JSON.stringify(payload);
}

export function decodeVpnFailure(message: string): Error {
  try {
    const payload = JSON.parse(message) as VpnFailurePayload;
    if (payload !== null && payload.vpnFailure === true && typeof payload.message === 'string') {
      const code = typeof payload.code === 'number' && Number.isFinite(payload.code)
        ? payload.code : undefined;
      return new VpnFailure(payload.message, code);
    }
  } catch (_) {}
  return new Error(message);
}

/**
 * ArkTS restricts `throw` to Error values only. Captured catch values are typed as
 * Object, so rethrow through this helper: real Errors keep their identity, anything
 * else is wrapped while preserving the original code and message.
 */
export function asRethrowable(error: Object): Error {
  if (error instanceof Error) {
    return error as Error;
  }
  const candidate = error as VpnFailure;
  const message = typeof candidate.message === 'string' ? candidate.message : String(error);
  const code = typeof candidate.code === 'number' && Number.isFinite(candidate.code)
    ? candidate.code : undefined;
  return new VpnFailure(message, code);
}
