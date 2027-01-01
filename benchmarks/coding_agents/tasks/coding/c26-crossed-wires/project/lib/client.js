import { CMD, frame, parse, toWire, fromWire } from "./frames.js";
import { checkWeek } from "./plan.js";

export class HeatError extends Error {}

export class HeatClient {
  constructor(link, { timeout = 500 } = {}) {
    this.link = link;
    this.timeout = timeout;
    this.waiting = null;
    this.closed = false;
    this.stats = { sent: 0, lost: 0 };
    link.onData((bytes) => this.#incoming(bytes));
  }

  #incoming(bytes) {
    const msg = parse(bytes);
    if (!msg) return;
    const w = this.waiting;
    if (!w || w.cmd !== msg.cmd) return; // not ours, drop it
    this.waiting = null;
    clearTimeout(w.timer);
    w.resolve(msg);
  }

  #ask(cmd, a, b) {
    if (this.closed) return Promise.reject(new HeatError("closed"));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.stats.lost++;
        this.waiting = null;
        reject(new HeatError("no answer"));
      }, this.timeout);
      this.waiting = { cmd, resolve, reject, timer };
      this.stats.sent++;
      this.link.write(frame(cmd, a, b));
    });
  }

  async temperature(room) {
    return fromWire((await this.#ask(CMD.TEMP, room)).y);
  }

  async target(room) {
    return fromWire((await this.#ask(CMD.TARGET, room)).y);
  }

  async setTarget(room, degrees) {
    if (!(degrees >= 5 && degrees <= 30)) throw new RangeError("5 to 30 degrees");
    await this.#ask(CMD.SET_TARGET, room, toWire(degrees));
  }

  async readWeek() {
    const days = [];
    for (let i = 0; i < 7; i++) {
      const m = await this.#ask(CMD.DAY, i);
      days.push({ up: m.x, down: m.y });
    }
    return days;
  }

  async saveWeek(days) {
    checkWeek(days);
    for (let i = 0; i < 7; i++) {
      await this.#ask(CMD.SET_DAY, (i << 5) | days[i].up, days[i].down);
    }
  }

  close() {
    this.closed = true;
    this.link.close();
  }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
