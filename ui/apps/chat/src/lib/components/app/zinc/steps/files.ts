// The files a chat's steps wrote or changed, newest content last.
import type { ToolStep } from '#lib/types/database.d.ts';
import { heredocs } from './heredoc.ts';
import { arg, kindOf, stateOf } from './labels.ts';

export interface ChatFile {
	path: string;
	/** the whole text, when a step carried it */
	content?: string;
	/** where zn serves it */
	url?: string;
	writing: boolean;
	added?: number;
	/** a file tool wrote or changed it, not only a command */
	tool?: boolean;
	/** when it was last written, counting steps */
	at: number;
}

const NOISE = /(^|\/)(target|node_modules|zig-out|\.zig-cache|build|dist|__pycache__|\.git)\/|(^|\/)\.[^/]+|\.lock$|-lock(\.json|\.yaml)?$|\.pyc$/;
/** build and cache output, lock files, hidden files */
export const isBuildOutput = (path: string) => NOISE.test(path);

const lineCount = (s: string) => (s ? s.replace(/\n$/, '').split('\n').length : 0);

export function filesOf(steps: ToolStep[], conv?: string): ChatFile[] {
	const out = new Map<string, ChatFile>();
	const served = (path: string) => (conv && !path.startsWith('/') ? `/zinc/files/w/${conv}/${path.split('/').map(encodeURIComponent).join('/')}` : undefined);
	let at = 0;
	const put = (path: string, next: Partial<ChatFile>, written = true) => {
		if (!path) return;
		const was = out.get(path);
		out.set(path, { ...was, writing: false, ...next, path, at: written || !was ? ++at : was.at });
	};
	for (const t of steps) {
		const state = stateOf(t);
		if (state === 'skipped' || (state === 'failed' && kindOf(t.name) !== 'run')) continue;
		const kind = kindOf(t.name);
		const writing = t.ok === undefined;
		if (kind === 'write') {
			const path = t.file?.path || arg(t, 'path');
			const content = arg(t, 'content');
			put(path, { content, writing, tool: true, added: t.file?.added ?? lineCount(content), url: writing ? undefined : served(path) });
		} else if (kind === 'edit') {
			const path = t.file?.path || arg(t, 'path');
			// the whole text is not in the step: ask zn for it
			put(path, { content: undefined, writing, tool: true, added: t.file?.added, url: served(path) });
		} else if (kind === 'run') {
			for (const f of heredocs(arg(t, 'code')).files)
				put(f.path, { content: f.append ? undefined : f.content, writing: !!t.writing, added: lineCount(f.content), url: writing ? undefined : served(f.path) });
		}
		for (const f of t.files ?? []) {
			const known = out.get(f.name);
			put(f.name, { ...known, url: f.url }, false);
		}
	}
	return [...out.values()];
}

/** The file a reply is mostly about: the one with the most written lines. */
export function mainFile(files: ChatFile[]): string | undefined {
	return files.filter((f) => f.tool || !isBuildOutput(f.path)).reduce<ChatFile | undefined>((best, f) => ((f.added ?? 0) > (best?.added ?? -1) ? f : best), undefined)?.path;
}

/** the first line (from 0) a unified diff changes, in the new file */
export function changedAt(diff: string): number | undefined {
	const lines = diff.split('\n');
	const head = lines.findIndex((l) => l.startsWith('@@'));
	const start = /^@@ -\d+(?:,\d+)? \+(\d+)/.exec(lines[head] ?? '');
	if (!start) return undefined;
	let n = Number(start[1]);
	for (const l of lines.slice(head + 1)) {
		if (l.startsWith('+') || l.startsWith('-')) break;
		n++;
	}
	return Math.max(0, n - 1);
}
