import test from 'node:test';
import assert from 'node:assert/strict';
import { chunk, range, total, uniqBy } from './lists.js';

test('chunk', () => assert.deepEqual(chunk([1, 2, 3, 4, 5], 2), [[1, 2], [3, 4], [5]]));
test('chunk, no rest', () => assert.deepEqual(chunk([1, 2, 3, 4], 2), [[1, 2], [3, 4]]));
test('uniqBy', () => {
  const list = [{ a: 1, b: 1 }, { a: 1, b: 2 }, { a: 2, b: 3 }];
  assert.deepEqual(uniqBy(list, (x) => x.a), [{ a: 1, b: 1 }, { a: 2, b: 3 }]);
});
test('range', () => assert.deepEqual(range(2, 8, 2), [2, 4, 6]));
test('total', () => assert.equal(total([1, NaN, 2, Infinity]), 3));
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
