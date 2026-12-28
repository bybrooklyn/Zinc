#!/usr/bin/env node
import { readFileSync, writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { createGame, step, undo, view } from '../src/game.js';
import { serialize, deserialize } from '../src/save.js';
import { draw } from '../src/draw.js';

const [map = 'maps/first.txt', seed = '1'] = process.argv.slice(2);
let game = createGame(readFileSync(map, 'utf8'), Number(seed));
const show = () => console.log(draw(game) + `turn ${game.turn}` + (view(game).solved ? '  solved!' : ''));

show();
for await (const line of createInterface({ input: process.stdin })) {
  const [word, name] = line.trim().split(/\s+/);
  if (word === 'q') break;
  if (word === 'save') writeFileSync(`saves/${name}.json`, serialize(game));
  else if (word === 'load') game = deserialize(readFileSync(`saves/${name}.json`, 'utf8'));
  else if (word === 'u') undo(game);
  else if (!step(game, word)) console.log('no');
  show();
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
