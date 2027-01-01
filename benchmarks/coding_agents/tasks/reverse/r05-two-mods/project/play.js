// node play.js [days] [seed]   plays the allotment with the mods of mods/mods.json, in that order
const { createGame } = require('./dist/allotment.min.js');
const names = require('./mods/mods.json');

const days = Number(process.argv[2] || 30);
const game = createGame(Number(process.argv[3] || 3));
for (const name of names) require(`./mods/${name}/mod.js`)(game);
for (let i = 0; i < days; i++) game.endDay();

for (const line of game.log) console.log(line);
for (const p of game.plots) console.log(`${p.name.padEnd(7)} moisture ${String(p.moisture).padStart(3)}  growth ${p.growth}`);
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
