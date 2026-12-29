const test = require('node:test');
const assert = require('node:assert');
const { next } = require('./cronkit');

test('every five minutes', () => {
  assert.strictEqual(next('*/5 * * * *', new Date('2026-01-01T00:01:30Z')).toISOString(), '2026-01-01T00:05:00.000Z');
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
