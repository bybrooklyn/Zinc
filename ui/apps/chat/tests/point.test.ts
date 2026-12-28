import { expect, test } from 'bun:test';
import { DRAFTING, pointOf } from '../src/lib/components/app/notebook/point.ts';

test('the first sentence of the newest paragraph that says something', () => {
	expect(pointOf('First the links.\n\nHmm, symlinks on Windows need their own call. Then tests.')).toBe('Symlinks on Windows need their own call');
	expect(pointOf('## Plan\n\n- The copy keeps the file times.\n- Wait, ok.')).toBe('The copy keeps the file times');
});

test('openers, talk and code are left out', () => {
	expect(pointOf('Let me check how GNU cp treats links.\n')).toBe('Check how GNU cp treats links');
	expect(pointOf('The user wants a small program.\n')).toBeUndefined();
	expect(pointOf('The loop keeps every file time.\n\n```rust\nfn main() {}\n```\n\nOk.')).toBe('The loop keeps every file time');
});

test('a sentence still coming waits', () => {
	expect(pointOf('The tests all pass now.\n\nThe build on Windows')).toBe('The tests all pass now');
});

test('a thought inside a code block is drafting', () => {
	expect(pointOf('Here is the program.\n\n```rust\nfn main() {\n')).toBe(DRAFTING);
	expect(pointOf('Start.\n' + '    let x = 1;\n'.repeat(10))).toBe(DRAFTING);
});
