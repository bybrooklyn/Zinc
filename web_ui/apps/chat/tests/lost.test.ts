import { expect, test } from 'bun:test';
import { lostLink, onLost, probe } from '../src/lib/services/zn.service.ts';

test('a call that failed before anybody listened is told to the first listener, once', () => {
	lostLink();
	let told = 0;
	onLost(() => told++);
	expect(told).toBe(1);
	onLost(() => told++);
	expect(told).toBe(1);
});

test('no answer at all is not the same as an old server', async () => {
	const was = globalThis.fetch;
	globalThis.fetch = (() => Promise.reject(new TypeError('Failed to fetch'))) as unknown as typeof fetch;
	expect(await probe('/zinc/conversations')).toBe(-1);
	globalThis.fetch = was;
});
