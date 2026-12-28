// A reply as lines in the order things happened: what was said and each step, several searches
// or page reads in a row sharing one. A thought has no line: it goes with the step after it. Only
// a thought no step followed stands by itself, last before the answer.
import type { Source, ToolStep } from '#lib/types/database.d.ts';
import { segments } from '../zinc/steps/timeline.ts';
import { arg, kindOf, label, present, stateOf } from '../zinc/steps/labels.ts';
import { site } from '../zinc/steps/web.ts';
import { hostOf, refused } from './ask.ts';

export type Item =
	| { kind: 'text'; key: string; text: string }
	| { kind: 'thought'; key: string; text: string }
	| { kind: 'step'; key: string; steps: ToolStep[]; thought?: string };

export const isWeb = (t: ToolStep) => !t.waiting && !refused(t) && (kindOf(t.name) === 'search' || kindOf(t.name) === 'fetch');

export function items(content: string, parts: string[] | undefined, steps: ToolStep[], reasoning: string): Item[] {
	const out: Item[] = [];
	const placed = steps.some((s) => s.thoughtAt !== undefined);
	let thought = 0;
	const think = (to: number) => {
		const text = reasoning.slice(thought, to).trim();
		thought = Math.max(thought, to);
		return text;
	};
	for (const s of segments(content, parts, steps)) {
		if (s.kind === 'text') {
			out.push({ kind: 'text', key: `t${out.length}`, text: s.text });
			continue;
		}
		for (const step of s.steps) {
			const last = out.at(-1);
			const before = step.thoughtAt === undefined ? '' : think(step.thoughtAt);
			if (isWeb(step) && last?.kind === 'step' && isWeb(last.steps[0])) {
				last.steps.push(step);
				if (before) last.thought = last.thought ? `${last.thought}\n\n${before}` : before;
				continue;
			}
			out.push({ kind: 'step', key: step.id, steps: [step], ...(before && { thought: before }) });
		}
	}
	// what no step followed, or all of it where a stored chat does not say when each fell
	const rest = reasoning.slice(placed ? thought : 0).trim();
	if (rest) {
		const end = out.at(-1)?.kind === 'text' ? out.pop() : undefined;
		out.push({ kind: 'thought', key: 'h', text: rest });
		if (end) out.push(end);
	}
	return out;
}

/** lines so far: the one being written counts */
export const lineCount = (t: ToolStep) => {
	const text = arg(t, 'content');
	if (!text) return 0;
	return (t.ok === undefined ? text : text.replace(/\n$/, '')).split('\n').length;
};

export interface Line {
	what: string;
	icon: 'globe' | 'term' | 'pen' | 'doc' | 'plug' | 'spark';
	/** the first site: its name, and its icon's address as zn serves it */
	site?: { name: string; icon?: string };
	live: boolean;
	failed: boolean;
}

export const domainOf = (s: Source) => (s.domain ?? site(s.url)).replace(/^www\./, '');

/** how many sites were looked at, and the first one */
function webLine(steps: ToolStep[]): Line {
	const busy = steps.some((t) => t.ok === undefined);
	const seen = new Map<string, string | undefined>();
	for (const t of steps) {
		if (['failed', 'skipped'].includes(stateOf(t))) continue;
		for (const s of t.sources ?? []) seen.set(domainOf(s), s.icon ?? seen.get(domainOf(s)));
		if (!t.sources?.length && kindOf(t.name) === 'fetch' && arg(t, 'url')) seen.set(site(arg(t, 'url')), undefined);
	}
	const [first] = seen;
	const searched = steps.some((t) => kindOf(t.name) === 'search');
	const n = seen.size;
	const query = arg(steps.findLast((t) => kindOf(t.name) === 'search') ?? steps[0], 'query');
	const failed = !busy && steps.every((t) => stateOf(t) === 'failed');
	const verb = searched ? (busy ? 'Searching' : 'Searched') : busy ? 'Reading' : 'Read';
	let what: string;
	if (failed) what = searched ? 'The search found nothing' : `Could not open ${site(arg(steps[0], 'url')) || 'the page'}`;
	else if (n > 1) what = `${verb} ${n} websites`;
	else if (searched) what = busy && query ? `Searching for ${query}` : n ? `${verb} 1 website` : `${verb} the web`;
	else what = `${verb} ${first?.[0] ?? (site(arg(steps[0], 'url')) || 'a page')}`;
	return { what, icon: 'globe', site: first && { name: first[0], icon: first[1] }, live: busy, failed };
}

export function line(steps: ToolStep[], /** the turn is over */ over = false): Line {
	const t = steps.at(-1)!;
	if (isWeb(t)) return webLine(steps);
	const state = stateOf(t);
	const live = state === 'running' || state === 'writing';
	const kind = kindOf(t.name);
	const icon = kind === 'run' ? 'term' : kind === 'write' || kind === 'edit' ? 'pen' : kind === 'other' ? 'plug' : 'doc';
	const own = (t.description || arg(t, 'description')).trim();
	const path = arg(t, 'path') || t.file?.path || '';
	// a description written in the present does not stand once the step is done
	const said = /^\w{3,}ing\b/i.test(own) ? '' : own;
	if (kind === 'fetch' && (state === 'waiting' || refused(t))) {
		const host = hostOf(arg(t, 'url')) || 'the page';
		const live = !over && state === 'waiting';
		return { what: live ? `Wants to open ${host}` : `Didn't open ${host}`, icon: 'globe', live, failed: false };
	}
	// the model's own words first, then zn's, then plain ones
	let what = label(t);
	if (refused(t)) return { what: `${label({ ...t, ok: true })}: you did not allow it`, icon, live: false, failed: false };
	if (over && live) what = `${own ? present(own) : what}, which did not finish`;
	else if (live) what = own ? present(own) : t.summary || what;
	else if (state === 'ok') {
		what = said || t.done || label({ ...t, description: '', args: { ...(t.args as Record<string, unknown>), description: '' } });
		if (!said && (kind === 'write' || kind === 'edit') && path) {
			const f = t.file;
			const lines = f?.lines ?? f?.added ?? lineCount(t);
			if (f?.removed) what += `, ${f.added} added, ${f.removed} removed`;
			else if (lines) what += `, ${lines} ${lines === 1 ? 'line' : 'lines'}`;
		}
	} else if (state === 'failed') {
		const why = t.summary && !/^Exit /.test(t.summary) ? `: ${t.summary}` : '';
		what = `${what.replace(/: failed( \(.*\))?$/, '')}, which did not work${why}`;
	} else if (state === 'waiting') what = `${own ? present(own) : what}, waiting for your permission`;
	return { what, icon, live: !over && (live || state === 'waiting'), failed: state === 'failed' };
}
