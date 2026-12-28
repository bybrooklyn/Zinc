export interface Parcel {
  id: number;
  locker: string;
  name: string;
  waiting: boolean;
}

/** Everything lives in one JSON file. It is small: a few hundred parcels. */
export class Store {
  constructor(private path: string) {}

  private async read(): Promise<Parcel[]> {
    const file = Bun.file(this.path);
    if (!(await file.exists())) return [];
    return (await file.json()) as Parcel[];
  }

  private async write(all: Parcel[]) {
    await Bun.write(this.path, JSON.stringify(all, null, 1));
  }

  async add(locker: string, name: string): Promise<Parcel> {
    const all = await this.read();
    const parcel = { id: all.length + 1, locker, name, waiting: true };
    all.push(parcel);
    await this.write(all);
    return parcel;
  }

  async get(id: number): Promise<Parcel | undefined> {
    return (await this.read()).find((p) => p.id === id);
  }

  async list(locker: string | null): Promise<Parcel[]> {
    const all = await this.read();
    return locker ? all.filter((p) => p.locker === locker) : all;
  }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
