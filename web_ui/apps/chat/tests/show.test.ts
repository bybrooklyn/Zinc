// `show`: its events onto a reply's steps, and the choose card's pictures.
import { expect, test } from 'bun:test';
import { question } from '../src/lib/components/app/notebook/ask.ts';
import { applyTool } from '../src/lib/components/app/zinc/steps/apply.ts';
import { label } from '../src/lib/components/app/zinc/steps/labels.ts';
import type { ToolStep } from '../src/lib/types/database.d.ts';

const shown = [
	{ url: '/zinc/files/w/c1/a.png', name: 'Red', label: 'Red', source: 'a.png', mime: 'image/png' },
	{ url: '/zinc/files/w/c1/b.jpg', name: 'Blue', label: 'Blue', source: 'https://x.example/b.jpg', mime: 'image/jpeg' },
];

test('a show_ask waits with its pictures; the pick is the label', () => {
	const t: ToolStep[] = [];
	applyTool(t, { type: 'tool_start', id: 's1', name: 'show', args: { mode: 'choose' } }, 0, 1);
	applyTool(t, { type: 'show_ask', id: 's1', name: 'show', question: 'Which door?', options: shown.map((h, i) => ({ n: i + 1, label: h.label, caption: h.caption, url: h.url, source: h.source })) }, 0, 2);
	expect(t[0].waiting).toBe(true);
	expect(t[0].showAsk?.question).toBe('Which door?');
	const q = question(t[0]);
	expect(q.title).toBe('Which door?');
	expect(q.pictures).toHaveLength(2);
	expect(q.pictures?.[1]).toMatchObject({ n: 2, label: 'Blue', url: '/zinc/files/w/c1/b.jpg' });
	expect(label(t[0])).toBe('Showing pictures');
	applyTool(t, { type: 'tool_end', id: 's1', ok: true, summary: 'Chose 2. Blue', shown }, 0, 3);
	expect(t[0].waiting).toBe(false);
	expect(t[0].shown).toHaveLength(2);
	expect(label(t[0])).toBe('Showed pictures');
});

test('a gallery step carries its pictures and says so', () => {
	const t: ToolStep[] = [];
	applyTool(t, { type: 'tool_end', id: 'g1', name: 'show', ok: true, summary: 'Showed 2 pictures', shown }, 0, 1);
	expect(t[0].shown?.[0].url).toBe('/zinc/files/w/c1/a.png');
	expect(label(t[0])).toBe('Showed pictures');
});

test('a draw step carries a chart block the rich parser reads', async () => {
	const { parseRichBlock } = await import('../src/lib/components/app/zinc/rich/rich-blocks.ts');
	const chart = JSON.stringify({ type: 'chart', kind: 'bar', labels: ['a', 'b'], series: [{ name: 'raw', values: [1, 2] }] });
	const t: ToolStep[] = [];
	applyTool(t, { type: 'tool_end', id: 'd1', name: 'show', ok: true, shown: [{ chart, title: 'Speed' }] }, 0, 1);
	expect(parseRichBlock(t[0].shown![0].chart!)).toMatchObject({ type: 'chart', kind: 'bar' });
});
