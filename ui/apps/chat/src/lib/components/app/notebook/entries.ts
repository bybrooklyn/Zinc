// A reply as the notebook draws it: rows of a margin note beside what was said or done.
import type { ToolStep } from '#lib/types/database.d.ts';
import { segments } from '../zinc/steps/timeline.ts';
import { arg, duration, exitCode, kindOf, label, stateOf } from '../zinc/steps/labels.ts';
import { site } from '../zinc/steps/web.ts';

export interface Entry {
	key: string;
	text?: string;
	/** one step, or neighbouring searches and pages */
	steps: ToolStep[];
	/** the words came after the step: they stand under it */
	after?: boolean;
}

export const isWeb = (t: ToolStep) => !t.waiting && (kindOf(t.name) === 'search' || kindOf(t.name) === 'fetch');

/** what was said goes with the first step after it; each further step has its own row */
export function entries(content: string, parts: string[] | undefined, steps: ToolStep[]): Entry[] {
	const out: Entry[] = [];
	let text: string | undefined;
	for (const s of segments(content, parts, steps)) {
		if (s.kind === 'text') {
			if (text !== undefined) out.push({ key: `t${out.length}`, text, steps: [] });
			text = s.text;
			continue;
		}
		for (const step of s.steps) {
			const last = out.at(-1);
			if (isWeb(step) && text === undefined && last?.steps.length && isWeb(last.steps[0])) last.steps.push(step);
			else out.push({ key: step.id, text, steps: [step] });
			text = undefined;
		}
	}
	if (text !== undefined) out.push({ key: `t${out.length}`, text, steps: [] });
	// words that end a turn start level with the step before them, not on a row of their own
	const [last, before] = [out.at(-1), out.at(-2)];
	if (last && !last.steps.length && before?.steps.length && before.text === undefined) {
		out.splice(-2, 2, { ...before, text: last.text, after: true });
	}
	return out;
}

const base = (p: string) => p.split('/').pop()!;
/** lines so far: the one being written counts */
export const lineCount = (t: ToolStep) => {
	const text = arg(t, 'content');
	if (!text) return 0;
	return (t.ok === undefined ? text : text.replace(/\n$/, '')).split('\n').length;
};

export interface Note {
	what: string;
	detail: string;
	live: boolean;
	failed: boolean;
}

/** the margin says how much was looked at; the words searched for open on a click */
function webNote(steps: ToolStep[], busy: boolean): string {
	const pages = [...new Set(steps.filter((t) => kindOf(t.name) === 'fetch' && !['failed', 'skipped'].includes(stateOf(t))).map((t) => arg(t, 'url')).filter(Boolean))];
	if (pages.length) return `${busy ? 'Reading' : 'Read'} ${pages.length === 1 ? site(pages[0]) : `${pages.length} pages`}`;
	const n = steps.filter((t) => kindOf(t.name) === 'search').length;
	return `${busy ? 'Searching' : 'Searched'} ${n > 1 ? `${n} times` : 'the web'}`;
}

const secs = (ms: number) => duration(ms).replace('.0 s', ' s');

/** the two lines in the margin: what, then how it went; `now` for the running time */
export function note(steps: ToolStep[], now: number, /** name files with their folder */ folders = false): Note {
	const t = steps.at(-1)!;
	const state = stateOf(t);
	const live = state === 'running' || state === 'writing';
	const ms = t.ms ?? (live && t.startedAt ? now - t.startedAt : undefined);
	const time = ms !== undefined && ms >= (live ? 1000 : 100) ? secs(live ? Math.floor(ms / 1000) * 1000 : ms) : '';

	if (isWeb(t)) {
		const busy = steps.some((s) => s.ok === undefined);
		const total = steps.reduce((n, s) => n + (s.ms ?? 0), 0);
		return { what: webNote(steps, busy), detail: busy ? time : total >= 100 ? secs(total) : '', live: busy, failed: false };
	}
	const kind = kindOf(t.name);
	const failed = state === 'failed';
	const own = (t.description || arg(t, 'description')).trim();
	const path = arg(t, 'path') || t.file?.path || '';
	let what = label(t);
	if (!own && !folders && path && (kind === 'write' || kind === 'edit' || kind === 'read')) what = what.replace(path, base(path));
	// the line under says what went wrong
	if (failed) what = what.replace(/: failed( \(.*\))?$/, '');

	let detail = time;
	const summary = t.summary ?? '';
	if (state === 'waiting') detail = 'waiting for your permission';
	else if (state === 'skipped') detail = '';
	else if (failed) {
		const code = exitCode(t);
		detail = code !== undefined ? `failed, exit code ${code}` : /^Exit /.test(summary) || !summary ? 'failed' : `failed: ${summary}`;
	} else if (kind === 'write' || kind === 'edit') {
		const f = t.file;
		const lines = live ? lineCount(t) : (f?.lines ?? f?.added ?? lineCount(t));
		const changed = !live && f?.removed ? `+${f.added} −${f.removed}` : lines ? `${lines} ${lines === 1 ? 'line' : 'lines'}` : '';
		detail = [changed, live ? time : ''].filter(Boolean).join(', ');
	} else if (!live && summary && !/^(Exit |Wrote )/.test(summary)) detail = summary;
	return { what, detail, live: live || state === 'waiting', failed };
}
