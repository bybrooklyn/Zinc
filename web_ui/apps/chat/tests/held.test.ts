import { describe, expect, test } from 'bun:test';
import { decide, load, save, seen, type Held, type Queues } from '../src/lib/components/app/notebook/held.ts';

const q: Held[] = [{ id: 'a', text: 'one' }, { id: 'b', text: 'two' }];
const memory = () => {
	const m = new Map<string, string>();
	return { getItem: (k: string) => m.get(k) ?? null, setItem: (k: string, v: string) => void m.set(k, v) };
};

describe('held messages', () => {
	test('wait while the turn runs, then leave one by one in order', () => {
		expect(decide(q, 'running').do).toBe('wait');
		const first = decide(q, 'ok');
		expect(first).toEqual({ do: 'send', next: q[0], rest: [q[1]] });
		expect(decide([q[1]], 'ok')).toEqual({ do: 'send', next: q[1], rest: [] });
		expect(decide([], 'ok').do).toBe('wait');
	});
	test('a stopped or failed turn puts all of them back in the field', () => {
		expect(decide(q, 'bad')).toEqual({ do: 'back', text: 'one\n\ntwo' });
	});
	test('each chat keeps its own', () => {
		const all: Queues = { x: q, y: [{ id: 'c', text: 'other' }] };
		const s = memory();
		save(s, all);
		expect(load(s).x.map((h) => h.text)).toEqual(['one', 'two']);
		expect(load(s).y.map((h) => h.text)).toEqual(['other']);
	});
	test('after a reload with nothing running they go back, not out', () => {
		const s = memory();
		save(s, { x: q });
		expect(decide(load(s).x, 'ok')).toEqual({ do: 'back', text: 'one\n\ntwo' });
	});
	test('after a reload into a running turn they are sent when it ends', () => {
		const s = memory();
		save(s, { x: q });
		const back = seen(load(s).x);
		expect(decide(back, 'running').do).toBe('wait');
		expect(decide(back, 'ok').do).toBe('send');
	});
});
