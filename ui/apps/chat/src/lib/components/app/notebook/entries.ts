// A reply as the notebook draws it: rows of a margin note beside what was said or done.
import type { ToolStep } from '#lib/types/database.d.ts';
import { segments } from '../zinc/steps/timeline.ts';
import { arg, duration, exitCode, kindOf, label, stateOf } from '../zinc/steps/labels.ts';
import { webLabel } from '../zinc/steps/web.ts';

export interface Entry {
	key: string;
	text?: string;
	/** one step, or neighbouring searches and pages */
	steps: ToolStep[];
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

const secs = (ms: number) => duration(ms).replace('.0 s', ' s');

/** the two lines in the margin: what, then how it went; `now` for the running time */
export function note(steps: ToolStep[], now: number): Note {
	const t = steps.at(-1)!;
	const state = stateOf(t);
	const live = state === 'running' || state === 'writing';
	const ms = t.ms ?? (live && t.startedAt ? now - t.startedAt : undefined);
	const time = ms !== undefined && ms >= (live ? 1000 : 100) ? secs(live ? Math.floor(ms / 1000) * 1000 : ms) : '';

	if (isWeb(t)) {
		const busy = steps.some((s) => s.ok === undefined);
		const total = steps.reduce((n, s) => n + (s.ms ?? 0), 0);
		return { what: webLabel(steps), detail: busy ? time : total >= 100 ? secs(total) : '', live: busy, failed: false };
	}
	const kind = kindOf(t.name);
	const failed = state === 'failed';
	const own = (t.description || arg(t, 'description')).trim();
	const path = arg(t, 'path') || t.file?.path || '';
	let what = label(t);
	if (!own && path && (kind === 'write' || kind === 'edit' || kind === 'read')) what = what.replace(path, base(path));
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
