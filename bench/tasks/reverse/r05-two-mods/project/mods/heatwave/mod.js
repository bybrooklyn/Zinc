// Heat wave: ten hot days in the middle of every thirty. Plots dry out faster.
const HOTTER = 8;

module.exports = function (game) {
  game.endDay = function () {
    this.day++;
    const w = this.weatherFor(this.day);
    const inWave = (this.day - 1) % 30 >= 9 && (this.day - 1) % 30 < 19;
    if (inWave) w.temp += HOTTER;
    if ((this.day - 1) % 30 === 9) this.log.push(`day ${this.day}: a heat wave begins`);
    this.history.push({ day: this.day, rain: w.rain, temp: w.temp });
    for (const plot of this.plots) {
      const m = plot.moisture + w.rain - this.evaporation(plot, w);
      plot.moisture = m < 0 ? 0 : m > 100 ? 100 : m;
      this.grow(plot, w);
    }
    return this;
  };
};
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
