import { fileIo as fs } from '@kit.CoreFileKit';
import { ServiceRpc } from './service_rpc';

const USAGE_SLOT_MILLIS = 15 * 60 * 1000;
const MERGE_BELOW = 256 * 1024;
const LIMIT = 2000;
const LAST_TAKES = 2;
const TEMPORARY = 'kept.tmp';
const NAME_PATTERN = /^[0-9]{1,18}\.json$/;

interface UsageBatch {
  id: number;
  entries: Array<Record<string, Object>>;
}

interface UsageSwitch {
  on: boolean;
  resolve: () => void;
  reject: (error: Error) => void;
}

interface UsageAck {
  id: number;
}

interface Unlisted {
  name: string;
  quarter: number;
}

function jsonStringify(value: Object): string {
  return JSON.stringify(value);
}

function entryKey(entry: Record<string, Object>): string {
  const keys: Array<string> = [];
  for (const key of Object.keys(entry)) {
    if (key !== 'up' && key !== 'down') {
      keys.push(key);
    }
  }
  keys.sort();
  const parts: Array<string> = [];
  for (const key of keys) {
    parts.push(`${key}=${jsonStringify(entry[key])}`);
  }
  return parts.join('\u0000');
}

function mergeBatches(existing: string, added: string): string {
  const result = JSON.parse(existing) as UsageBatch;
  const next = JSON.parse(added) as UsageBatch;
  const order: Array<string> = [];
  const sums = new Map<string, Record<string, Object>>();
  for (const entry of result.entries.concat(next.entries)) {
    const key = entryKey(entry);
    const sum = sums.get(key);
    if (sum === undefined) {
      sums.set(key, entry);
      order.push(key);
    } else {
      const up = sum['up'];
      const down = sum['down'];
      const addUp = entry['up'];
      const addDown = entry['down'];
      sum['up'] = (typeof up === 'number' ? up : 0) + (typeof addUp === 'number' ? addUp : 0);
      sum['down'] = (typeof down === 'number' ? down : 0) + (typeof addDown === 'number' ? addDown : 0);
    }
  }
  const entries: Array<Record<string, Object>> = [];
  for (const key of order) {
    const sum = sums.get(key);
    if (sum !== undefined) {
      entries.push(sum);
    }
  }
  result.entries = entries;
  return JSON.stringify(result);
}

export class UsageSpool {
  private readonly dir: string;
  private readonly rpc: ServiceRpc;
  private readonly onKept: () => void;
  private readonly switches: Array<UsageSwitch> = [];
  private chain: Promise<void>;
  private unlisted: Unlisted | null = null;
  private lastKept = 0;
  private enabled = false;
  private recording = false;

  constructor(filesDir: string, rpc: ServiceRpc, onKept: () => void) {
    this.dir = `${filesDir}/usage-spool`;
    this.rpc = rpc;
    this.onKept = onKept;
    this.chain = Promise.resolve();
  }

  private enqueue<T>(work: () => Promise<T>): Promise<T> {
    const next = this.chain.then(work, work);
    this.chain = next.then(() => {}, () => {});
    return next;
  }

  accept(on: boolean): Promise<void> {
    const last = this.switches.length > 0 ? this.switches[this.switches.length - 1] : undefined;
    if (last !== undefined && last.on === on) {
      return new Promise<void>((resolve, reject) => {
        const previousResolve = last.resolve;
        const previousReject = last.reject;
        last.resolve = () => {
          previousResolve();
          resolve();
        };
        last.reject = (error: Error) => {
          previousReject(error);
          reject(error);
        };
      });
    }
    if (last === undefined && on === this.enabled) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve, reject) => {
      this.switches.push({ on, resolve, reject });
    });
  }

  applySwitches(): Promise<boolean> {
    return this.enqueue(async () => {
      return this.carryOut();
    });
  }

  private async carryOut(): Promise<boolean> {
    let opened = false;
    while (this.switches.length > 0) {
      const next = this.switches[0];
      try {
        if (next.on) {
          await this.keepIfRoom();
        } else {
          await this.close();
        }
      } catch (error) {
        const queued = this.switches.slice();
        for (const entry of queued) {
          entry.reject(error as Error);
        }
        this.switches.length = 0;
        throw new Error(error instanceof Error ? error.message : 'Usage spool failed');
      }
      opened = next.on;
      this.switches.shift();
      this.enabled = next.on;
      next.resolve();
    }
    return opened;
  }

  collect(): Promise<void> {
    return this.enqueue(async () => {
      const opened = await this.carryOut();
      if (this.enabled && !opened) {
        await this.keepIfRoom();
      }
    });
  }

  endRun(): Promise<void> {
    return this.enqueue(async () => {
      await this.carryOut();
      if (this.enabled) {
        for (let i = 0; i < LAST_TAKES; i++) {
          await this.keepLast();
        }
      }
    });
  }

  private async close(): Promise<void> {
    if (!this.recording) {
      return;
    }
    try {
      for (let i = 0; i < LAST_TAKES; i++) {
        await this.keepLast();
      }
    } finally {
      await this.stop();
    }
  }

  private async stop(): Promise<void> {
    try {
      await this.rpc.call('usage.stop');
    } catch (error) {
      console.warn(`[UsageSpool] usage.stop failed: ${error}`);
    }
    this.recording = false;
  }

  private async keepIfRoom(): Promise<void> {
    const batch = await this.take();
    if (batch === null) {
      return;
    }
    if (this.files().length < LIMIT) {
      await this.keep(batch);
    } else {
      await this.ack(batch.id);
    }
  }

  private async keepLast(): Promise<void> {
    const batch = await this.take();
    if (batch !== null) {
      await this.keep(batch);
    }
  }

  private async take(): Promise<UsageBatch | null> {
    this.recording = true;
    const result = await this.rpc.call('usage.take');
    if (result === null) {
      return null;
    }
    const batch = result as UsageBatch;
    if (batch.id === 0 || batch.entries === undefined) {
      return null;
    }
    return batch;
  }

  private async keep(batch: UsageBatch): Promise<void> {
    if (batch.id !== this.lastKept) {
      this.add(batch);
      this.lastKept = batch.id;
      this.onKept();
    }
    await this.ack(batch.id);
  }

  private async ack(id: number): Promise<void> {
    try {
      const ack: UsageAck = { id: id };
      await this.rpc.call('usage.ack', ack);
    } catch (error) {
      console.warn(`[UsageSpool] usage.ack failed: ${error}`);
    }
  }

  private add(batch: UsageBatch): void {
    const quarter = Math.floor(Date.now() / USAGE_SLOT_MILLIS);
    const unlisted = this.unlisted;
    if (unlisted !== null && unlisted.quarter === quarter &&
      this.fileSize(unlisted.name) < MERGE_BELOW) {
      const existing = this.readText(unlisted.name);
      this.writeFile(unlisted.name, mergeBatches(existing, JSON.stringify(batch)));
      return;
    }
    const name = `${batch.id}.json`;
    this.writeFile(name, JSON.stringify(batch));
    this.unlisted = { name, quarter };
  }

  private ensureDir(): void {
    try {
      fs.accessSync(this.dir);
    } catch (error) {
      fs.mkdirSync(this.dir, true);
    }
  }

  private writeFile(name: string, content: string): void {
    this.ensureDir();
    const temporary = `${this.dir}/${TEMPORARY}`;
    const target = `${this.dir}/${name}`;
    const file = fs.openSync(
      temporary,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC,
    );
    try {
      fs.writeSync(file.fd, content);
    } finally {
      fs.closeSync(file);
    }
    fs.renameSync(temporary, target);
  }

  private readText(name: string): string {
    return fs.readTextSync(`${this.dir}/${name}`);
  }

  private fileSize(name: string): number {
    try {
      return fs.statSync(`${this.dir}/${name}`).size;
    } catch (error) {
      return 0;
    }
  }

  private files(): Array<string> {
    let names: Array<string>;
    try {
      names = fs.listFileSync(this.dir);
    } catch (error) {
      return [];
    }
    const kept: Array<string> = [];
    for (const name of names) {
      if (NAME_PATTERN.test(name)) {
        kept.push(name);
      }
    }
    kept.sort((a: string, b: string): number => {
      const left = Number(a.substring(0, a.length - 5));
      const right = Number(b.substring(0, b.length - 5));
      return left - right;
    });
    return kept;
  }

  kept(): Promise<Array<string>> {
    return this.enqueue(async () => {
      this.unlisted = null;
      return this.files();
    });
  }

  read(name: string): Promise<string> {
    return this.enqueue(async () => {
      if (!NAME_PATTERN.test(name)) {
        throw new Error(`Not a kept batch: ${name}`);
      }
      return this.readText(name);
    });
  }

  discard(name: string): Promise<void> {
    return this.enqueue(async () => {
      if (!NAME_PATTERN.test(name)) {
        throw new Error(`Not a kept batch: ${name}`);
      }
      fs.unlinkSync(`${this.dir}/${name}`);
    });
  }

  clear(): Promise<void> {
    return this.enqueue(async () => {
      this.enabled = false;
      await this.stop();
      this.unlisted = null;
      let names: Array<string> = [];
      try {
        names = fs.listFileSync(this.dir);
      } catch (error) {
        return;
      }
      for (const name of names) {
        fs.unlinkSync(`${this.dir}/${name}`);
      }
    });
  }
}
