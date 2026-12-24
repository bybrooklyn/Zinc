import assert from 'node:assert/strict';
import test from 'node:test';
import { parse, UsageError } from './options.ts';
import { options } from './ship.ts';

const get = (...argv: string[]) => parse(options, argv);

test('full names', () => {
  assert.equal(get('--version').values.version, true);
  assert.equal(get('--jobs', '4').values.jobs, 4);
  assert.equal(get('--jobs=4').values.jobs, 4);
});

test('letters', () => {
  assert.deepEqual(get('-Vo', 'x', 'a', '-ty', '-t', 'z').values.tag, ['y', 'z']);
  assert.equal(get('-ox').values.output, 'x');
});

test('errors', () => {
  assert.throws(() => get('--nope'), UsageError);
  assert.throws(() => get('--jobs', 'many'), UsageError);
  assert.throws(() => get('--no-'), /ambiguous/);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
