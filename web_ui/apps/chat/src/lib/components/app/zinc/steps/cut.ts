// A reply that was cut: why, in a quiet line under it. Newer replies carry the reason as
// a tag in their timings (`cut`, from the tool loop); older ones carry a server note at
// the end of their text, which leaves the text here and takes its place. A stored error
// name is said in the same plain words as a live one.
import type { DatabaseMessage } from '#lib/types/database.d.ts';
import { trouble } from './errors.ts';

const NOTES: [RegExp, string][] = [
	[/\s*\[Stopped: the step limit was reached[^\]]*\]\s*$/, 'Stopped at the step limit.'],
	[/\s*\[Stopped: the reply was repeating itself\.\]\s*$/, 'Stopped: the reply was repeating itself.'],
	[/\s*\[Stopped: the same tool call kept failing[^\]]*\]\s*$/, 'Stopped: the same step kept failing.']
];

/** the tool loop's cut tags, in the page's words */
const CUTS: Record<string, string> = {
	context_full: 'Stopped: the chat no longer fits the context. Compact the chat or start a new one.',
	step_limit: 'Stopped at the step limit.',
	truncated: 'The reply reached its length limit.',
	idle_timeout: 'Stopped: the reply made no progress for a while (its time cap). Try again.',
	time_limit: 'Stopped: the reply reached its time cap. Try again.',
	looped: 'Stopped: the reply was repeating itself.',
	doom_loop: 'Stopped: the same step kept failing.',
	repeated: 'Stopped: the same call kept giving the same result.',
	answer_now: 'Stopped before answering: Answer now was pressed while tools were still running.',
	stopped: 'Stopped.',
	shutdown: 'Stopped: Zinc was shut down.'
};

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
	const t = m.timings;
	if (t?.cut && CUTS[t.cut]) return CUTS[t.cut];
	const note = stripNote(m.content).why;
	if (note) return note;
	if (t?.error) return trouble(t.error).text;
	if (t?.truncated) return 'The reply reached its length limit.';
	if (t?.stopped) return t.shutdown ? 'Stopped: Zinc was shut down.' : 'Stopped.';
	return undefined;
}
