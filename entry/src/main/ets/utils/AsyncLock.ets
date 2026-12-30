/**
 * Async mutex absorbed from tljk/FlClash-ohos (utils/Lock.ets) to serialize
 * VPN extension connect/disconnect and tunnel state transitions cleanly.
 */
export class AsyncLock {
  private locked: boolean = false;
  private waiters: Array<() => void> = [];

  acquire(): Promise<() => void> {
    return new Promise<() => void>((resolve: (release: () => void) => void) => {
      const release = (): void => {
        const next = this.waiters.shift();
        if (next !== undefined) {
          next();
        } else {
          this.locked = false;
        }
      };
      if (this.locked) {
        this.waiters.push(() => resolve(release));
      } else {
        this.locked = true;
        resolve(release);
      }
    });
  }
}
