/** Runs tasks one after another; a coalescing task asked for again before it starts runs once. */
export class Lifecycle {
  private tail: Promise<void> = Promise.resolve();
  private readonly waiting = new Map<() => Promise<void>, Promise<void>>();

  chain(task: () => Promise<void>): Promise<void> {
    this.tail = this.tail.then(task).catch(() => undefined);
    return this.tail;
  }

  coalesced(task: () => Promise<void>): () => Promise<void> {
    return () => {
      const queued = this.waiting.get(task);
      if (queued) return queued;
      const run = this.chain(async () => {
        this.waiting.delete(task);
        await task();
      });
      this.waiting.set(task, run);
      return run;
    };
  }
}
