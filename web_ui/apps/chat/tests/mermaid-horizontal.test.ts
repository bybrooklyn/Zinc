import { expect, test } from 'bun:test';
import { asVertical } from '../src/lib/components/app/content/MarkdownContent/mermaid-horizontal.ts';

test('a horizontal xychart turned vertical keeps its numbers and swaps its axes', () => {
	const src = 'xychart-beta horizontal\n    title "Speed"\n    x-axis "tokens per second" 0 --> 100\n    y-axis [Zinc, "llama.cpp"]\n    bar [80, 41.5]';
	expect(asVertical(src)).toBe(
		'xychart-beta\n    title "Speed"\n    y-axis "tokens per second" 0 --> 100\n    x-axis [Zinc, "llama.cpp"]\n    bar [80, 41.5]'
	);
});

test('other diagrams are left alone', () => {
	expect(asVertical('xychart-beta\nx-axis [a]\nbar [1]')).toBeNull();
	expect(asVertical('flowchart LR\nA --> B')).toBeNull();
	expect(asVertical('xychart-beta horizontal\nbar [1]')).toBe('xychart-beta\nbar [1]');
});
