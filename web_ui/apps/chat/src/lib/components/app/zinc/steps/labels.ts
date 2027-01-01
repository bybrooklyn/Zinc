// What a step says on its line: the model's own words, else plain words for the kind.
import type { ToolStep } from '#lib/types/database.d.ts';

export type Kind = 'read' | 'search' | 'fetch' | 'write' | 'edit' | 'run' | 'show' | 'other';
export type State = 'writing' | 'waiting' | 'running' | 'ok' | 'failed' | 'skipped';

export const kindOf = (name: string): Kind =>
	name === 'read_file' ? 'read'
	: name === 'web_search' || name === 'search_files' ? 'search'
	: name === 'fetch_url' ? 'fetch'
	: name === 'write_file' ? 'write'
	: name === 'edit_file' ? 'edit'
	: name === 'run_code' || name === 'shell' || name === 'bash' ? 'run'
	: name === 'show' ? 'show'
	: 'other';

/** an argument as text, from the finished call or from what is written so far */
export function arg(t: ToolStep, name: string): string {
	const a = t.args as Record<string, unknown> | undefined;
	const v = a && typeof a === 'object' ? a[name] : undefined;
	return typeof v === 'string' ? v : (t.input?.[name] ?? '');
}

export function stateOf(t: ToolStep): State {
	if (t.waiting) return 'waiting';
	if (t.dropped !== undefined) return 'skipped';
	if (t.ok === undefined) return t.writing ? 'writing' : 'running';
	if (t.ok) return 'ok';
	return /^(Not run|Stopped|Denied)/.test(t.summary ?? '') ? 'skipped' : 'failed';
}

export function exitCode(t: ToolStep): number | undefined {
	const m = /^Exit (-?\d+) in /.exec(t.summary ?? '') ?? /\nexit code (-?\d+)/.exec(t.preview ?? '');
	return m ? Number(m[1]) : undefined;
}

const host = (url: string) => {
	try {
		return new URL(url).host;
	} catch {
		return url;
	}
};
const toolName = (n: string) => n.replace(/^mcp__([^_]+)__/, '$1: ').replace(/_/g, ' ');

function plain(t: ToolStep, done: boolean): string {
	const path = arg(t, 'path') || arg(t, 'name') || t.file?.path || '';
	switch (kindOf(t.name)) {
		case 'write':
			return `${done ? 'Wrote' : 'Writing'} ${path || 'a file'}`;
		case 'edit':
			return `${done ? 'Edited' : 'Editing'} ${path || 'a file'}`;
		case 'run':
			return done ? 'Ran a command' : 'Running a command';
		case 'read':
			return `${done ? 'Read' : 'Reading'} ${path || 'a file'}`;
		case 'search':
			return `${done ? 'Searched for' : 'Searching for'} “${arg(t, 'query')}”`;
		case 'fetch':
			return `${done ? 'Read' : 'Reading'} ${host(arg(t, 'url')) || 'a page'}`;
		case 'show':
			return done ? 'Showed pictures' : 'Showing pictures';
		default:
			return toolName(t.name || 'tool');
	}
}

const ING: Record<string, string> = { built: 'building', ran: 'running', read: 'reading', wrote: 'writing', made: 'making', found: 'finding', got: 'getting', set: 'setting', sent: 'sending', took: 'taking', rewrote: 'rewriting' };

/** the model describes a step in the past tense; while it runs it is said in the present */
export function present(text: string): string {
	const [first = '', ...rest] = text.split(' ');
	const low = first.toLowerCase();
	const ing = ING[low] ?? (/[a-z]{2}ied$/.test(low) ? `${low.slice(0, -3)}ying` : /[a-z]{2}ed$/.test(low) ? `${low.slice(0, -2)}ing` : '');
	if (!ing) return text;
	return [first[0] === low[0] ? ing : ing[0].toUpperCase() + ing.slice(1), ...rest].join(' ');
}

export function label(t: ToolStep): string {
	const state = stateOf(t);
	const own = (t.description || arg(t, 'description')).trim();
	const done = state === 'ok' || state === 'failed';
	const text = own ? (done || state === 'skipped' ? own : present(own)) : plain(t, done);
	if (state === 'skipped') {
		const why = t.dropped || t.summary || 'Not run';
		return `${own || plain(t, false)}: ${why.startsWith('Denied') ? 'you did not allow it' : why.charAt(0).toLowerCase() + why.slice(1)}`;
	}
	if (state !== 'failed') return text;
	const code = exitCode(t);
	// the server's own summary says why, unless it is the bare exit line
	const why = code !== undefined ? `exit code ${code}` : /^Exit /.test(t.summary ?? '') ? '' : (t.summary ?? '');
	return `${text}: failed${why ? ` (${why})` : ''}`;
}

export function duration(ms: number): string {
	if (ms < 10_000) return `${(ms / 1000).toFixed(1)} s`;
	const s = Math.round(ms / 1000);
	if (s < 60) return `${s} s`;
	return s % 60 ? `${Math.floor(s / 60)} min ${s % 60} s` : `${s / 60} min`;
}

/** neighbours of one looking-up kind share a line */
export type Row = { kind: 'one'; step: ToolStep } | { kind: 'group'; of: Kind; steps: ToolStep[] } | { kind: 'web'; steps: ToolStep[] };

export function rows(steps: ToolStep[]): Row[] {
	const out: Row[] = [];
	for (const step of steps) {
		const k = kindOf(step.name);
		const last = out.at(-1);
		if ((k === 'search' || k === 'fetch') && !step.waiting) {
			if (last?.kind === 'web') last.steps.push(step);
			else out.push({ kind: 'web', steps: [step] });
			continue;
		}
		const reads = k === 'read' && stateOf(step) === 'ok';
		if (reads && last?.kind === 'group') last.steps.push(step);
		else if (reads && last?.kind === 'one' && kindOf(last.step.name) === 'read' && stateOf(last.step) === 'ok')
			out[out.length - 1] = { kind: 'group', of: k, steps: [last.step, step] };
		else out.push({ kind: 'one', step });
	}
	return out;
}

export const groupLabel = (of: Kind, n: number) => (of === 'read' ? `Read ${n} files` : `${n} steps`);

/** the one line a finished turn's steps fold into */
export function foldLine(steps: ToolStep[], ms?: number): string {
	// a page that would not open is no failure of the turn
	const failed = steps.filter((t) => stateOf(t) === 'failed' && kindOf(t.name) !== 'fetch' && kindOf(t.name) !== 'search').length;
	const total = ms || steps.reduce((n, t) => n + (t.ms ?? 0), 0);
	return [`${steps.length} steps`, failed ? `${failed} failed` : '', total ? duration(total) : ''].filter(Boolean).join(', ');
}
