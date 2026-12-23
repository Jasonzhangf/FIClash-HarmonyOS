export interface NativeBridge {
  startCore(): number;
  lastError(): string;
  openServiceSession(): number;
  closeServiceSession(session: number): void;
  sendServiceFrame(session: number, frame: string): boolean;
  takeServiceFrame(session: number, timeoutMs: number): Promise<string>;
  adoptFd(fd: number): number;
  closeFd(fd: number): void;
  setPlatformHost(enabled: boolean): boolean;
  startVpnHost(socketPath: string): boolean;
  waitVpnEvent(timeoutMs: number): Promise<string>;
  connectVpnHost(socketPath: string): number;
  sendTunFd(connection: number, fd: number): boolean;
  sendVpnStatus(connection: number, state: string, message: string): boolean;
  waitProtectRequest(connection: number, timeoutMs: number): Promise<string>;
  replyProtect(connection: number, requestId: number, ok: boolean): boolean;
  closeVpnConnection(connection: number): void;
}

export const nativeBridge = loadNativeModule('libentry.so') as NativeBridge;

interface RpcErrorPayload {
  code: number;
  message: string;
  data?: Object;
}

interface RpcMessage {
  id?: number;
  result?: Object | null;
  error?: RpcErrorPayload;
  method?: string;
}

export class EmptyParams {}

interface HelloProtocol {
  min: number;
  max: number;
}

interface HelloClient {
  name: string;
  version: string;
}

interface HelloParams {
  protocol: HelloProtocol;
  client: HelloClient;
}

interface PendingCall {
  resolve: (value: Object | null) => void;
  reject: (error: Error) => void;
  timer: number;
}

export class ServiceRpc {
  private session: number = 0;
  private nextId: number = 1;
  private pending: Map<number, PendingCall> = new Map();
  private closed: boolean = false;
  private helloPromise: Promise<Object | null> | null = null;

  get isOpen(): boolean {
    return this.session !== 0 && !this.closed;
  }

  open(): boolean {
    if (this.session !== 0) {
      return true;
    }
    this.session = nativeBridge.openServiceSession();
    if (this.session === 0) {
      return false;
    }
    this.closed = false;
    this.pump().catch((error: Error) => {
      console.warn(`[ServiceRpc] frame pump failed: ${error.message}`);
    });
    const hello: HelloParams = {
      protocol: { min: 1, max: 1 },
      client: { name: 'flclash', version: '0.9.6' },
    };
    this.helloPromise = this.call('core.hello', hello, 30000);
    this.helloPromise.catch((error: Error) => {
      console.warn(`[ServiceRpc] core.hello failed: ${error.message}`);
    });
    return true;
  }

  async hello(): Promise<string> {
    const promise = this.helloPromise;
    if (promise === null) {
      return 'Service session is not open';
    }
    try {
      await promise;
      return '';
    } catch (error) {
      return (error as Error).message;
    }
  }

  close(): void {
    this.closed = true;
    for (const entry of this.pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(new Error('Service session closed'));
    }
    this.pending.clear();
    this.helloPromise = null;
    const session = this.session;
    this.session = 0;
    if (session !== 0) {
      nativeBridge.closeServiceSession(session);
    }
  }

  call(method: string, params: Object = new EmptyParams(), timeoutMs: number = 30000): Promise<Object | null> {
    if (this.session === 0) {
      return Promise.reject(new Error('Service session is not open'));
    }
    const id = this.nextId++;
    const session = this.session;
    return new Promise<Object | null>((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject(new Error(`Core call timed out: ${method}`));
        }
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      const frame = JSON.stringify({ jsonrpc: '2.0', id, method, params });
      if (!nativeBridge.sendServiceFrame(session, frame)) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(new Error(`Unable to send core call: ${method}`));
      }
    });
  }

  private async pump(): Promise<void> {
    while (!this.closed && this.session !== 0) {
      const frame = await nativeBridge.takeServiceFrame(this.session, 2000);
      if (frame.length > 0) {
        this.handleFrame(frame);
      }
    }
  }

  private handleFrame(frame: string): void {
    let message: RpcMessage;
    try {
      message = JSON.parse(frame) as RpcMessage;
    } catch (error) {
      console.warn('[ServiceRpc] unreadable frame');
      return;
    }
    const id = message.id;
    if (id === undefined || id === null) {
      return;
    }
    const entry = this.pending.get(id);
    if (entry === undefined) {
      return;
    }
    this.pending.delete(id);
    clearTimeout(entry.timer);
    if (message.error !== undefined) {
      const error = message.error;
      const reason = error.message !== undefined && error.message.length > 0
        ? error.message
        : `core error ${error.code}`;
      entry.reject(new Error(reason));
      return;
    }
    entry.resolve(message.result === undefined ? null : message.result);
  }
}
