// A very small event bus. Everything in the workshop screen talks through it.
type Handler = (data: any) => void;

export class Bus<E> {
  private handlers = new Map<string, Handler[]>();

  /** Listens; the returned function stops it. */
  on(name: string, fn: Handler): () => void {
    const list = this.handlers.get(name) ?? [];
    this.handlers.set(name, [...list, fn]);
    return () => this.handlers.set(name, (this.handlers.get(name) ?? []).filter((h) => h !== fn));
  }

  once(name: string, fn: Handler): void {
    const stop = this.on(name, (data) => {
      stop();
      fn(data);
    });
  }

  emit(name: string, data?: any): void {
    for (const h of this.handlers.get(name) ?? []) h(data);
  }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
