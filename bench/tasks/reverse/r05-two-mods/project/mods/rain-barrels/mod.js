// Rain barrels: catch the rain, and water whatever is dry from the barrel.
const ROOM = 200;
const PER_PLOT = 20;

module.exports = function (game) {
  const endDay = game.endDay;
  let barrel = 0;

  game.endDay = function () {
    endDay.call(this);
    barrel = Math.min(ROOM, barrel + this.weatherFor(this.day).rain * 2);
    this.plots.forEach((plot, i) => {
      if (plot.moisture >= 30 || barrel <= 0) return;
      const some = Math.min(PER_PLOT, barrel);
      barrel -= some;
      this.water(i, some);
      this.log.push(`day ${this.day}: barrel watered the ${plot.name} (${some})`);
    });
    return this;
  };
};
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
