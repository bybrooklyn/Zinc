import { expect, test } from 'bun:test';
import { withoutOpenBlock } from '../src/lib/components/app/zinc/rich/rich-blocks.ts';

test('a block still being written is left out, all else stays', () => {
	for (const half of ['```zin', '```zinc-ui', '```zinc-ui\n{"type":"card","ite']) expect(withoutOpenBlock(`Before.\n\n${half}`)).toBe('Before.\n');
	const done = 'a\n```zinc-ui\n{}\n```\nb';
	expect(withoutOpenBlock(done)).toBe(done);
	const code = 'a\n```zig\nconst x = 1;';
	expect(withoutOpenBlock(code)).toBe(code);
	const quoted = '````md\n```zinc-ui\n{';
	expect(withoutOpenBlock(quoted)).toBe(quoted);
});
