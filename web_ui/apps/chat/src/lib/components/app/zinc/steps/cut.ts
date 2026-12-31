// A reply that was cut: the server's note leaves the text and a quiet line takes its place.
import type { DatabaseMessage } from '#lib/types/database.d.ts';

const NOTES: [RegExp, string][] = [
	[/\s*\[Stopped: the step limit was reached[^\]]*\]\s*$/, 'Stopped at the step limit.'],
	[/\s*\[Stopped: the reply was repeating itself\.\]\s*$/, 'Stopped: the reply was repeating itself.'],
	[/\s*\[Stopped: the same tool call kept failing[^\]]*\]\s*$/, 'Stopped: the same step kept failing.']
];

export function stripNote(content: string, parts?: string[]): { content: string; parts?: string[]; why?: string } {
	for (const [re, why] of NOTES) {
		const m = re.exec(content);
		if (!m) continue;
		const text = content.slice(0, m.index);
		let n = 0;
		const kept = parts?.map((p) => {
			const out = p.slice(0, Math.max(0, text.length - n));
			n += p.length;
			return out;
		});
		return { content: text, parts: kept, why };
	}
	return { content, parts };
}

export function cutWhy(m: DatabaseMessage): string | undefined {
	const note = stripNote(m.content).why;
	if (note) return note;
	const t = m.timings;
	if (t?.truncated) return 'The reply reached its length limit.';
	if (t?.stopped) return t.shutdown ? 'Stopped: Zinc was shut down.' : 'Stopped.';
	return undefined;
}
