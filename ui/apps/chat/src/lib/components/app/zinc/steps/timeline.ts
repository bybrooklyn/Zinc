// A reply in the order it happened: text, steps, text. Live steps carry `at` (characters of
// text before them); stored ones `after` (content parts before them).
import type { ToolStep } from '#lib/types/database.d.ts';

export type Segment = { kind: 'text'; text: string } | { kind: 'steps'; steps: ToolStep[] };

export function segments(content: string, parts: string[] | undefined, steps: ToolStep[]): Segment[] {
	const usable = parts?.length && parts.join('') === content.slice(0, parts.join('').length) ? parts : undefined;
	const ends: number[] = []; // where each part ends
	let n = 0;
	for (const p of usable ?? []) ends.push((n += p.length));
	const offset = (s: ToolStep) =>
		s.at ?? (s.after === undefined || (!usable && s.after > 0) ? undefined : s.after === 0 ? 0 : (ends[s.after - 1] ?? content.length));

	const placed = steps.map((step, i) => ({ step, i, at: offset(step) }));
	if (placed.some((p) => p.at === undefined)) {
		// an old stored chat: the steps first, then the text with a break between the parts
		const text = parts?.length ? parts.filter((p) => p.trim()).join('\n\n') : content;
		const out: Segment[] = [];
		if (steps.length) out.push({ kind: 'steps', steps });
		if (text.trim()) out.push({ kind: 'text', text });
		return out;
	}
	const list = (placed as { step: ToolStep; i: number; at: number }[]).sort((a, b) => a.at - b.at || a.i - b.i);
	const out: Segment[] = [];
	const text = (from: number, to: number) => {
		if (to <= from) return;
		const cuts = [from, ...ends.filter((e) => e > from && e < to), to];
		const t = cuts
			.slice(1)
			.map((e, i) => content.slice(cuts[i], e))
			.filter((p) => p.trim())
			.join('\n\n');
		if (t) out.push({ kind: 'text', text: t });
	};
	let from = 0;
	for (const { step, at } of list) {
		const to = Math.min(at, content.length);
		text(from, to);
		from = Math.max(from, to);
		const last = out.at(-1);
		if (last?.kind === 'steps') last.steps.push(step);
		else out.push({ kind: 'steps', steps: [step] });
	}
	text(from, content.length);
	return out;
}
