import { expect, test } from 'bun:test';
import { placeOffered } from '../src/lib/components/app/zinc/rich/place-offered.ts';

test('a button line is placed once, swapped, and never takes typed text', () => {
	expect(placeOffered('', '', 'A')).toBe('A');
	expect(placeOffered('A', 'A', 'A')).toBe('A');
	expect(placeOffered('A', 'A', 'B')).toBe('B');
	expect(placeOffered('mine', '', 'A')).toBe('mine\nA');
	expect(placeOffered('mine\nA', 'A', 'B')).toBe('mine\nB');
	expect(placeOffered('A edited', 'A', 'B')).toBe('A edited\nB');
});
