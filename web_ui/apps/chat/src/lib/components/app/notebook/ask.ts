// The words of a permission question. No raw tool names, and nothing that would run is left out.
import type { ToolStep } from '#lib/types/database.d.ts';
import { arg, kindOf } from '../zinc/steps/labels.ts';

/** characters that hide or reorder text are shown as their codes */
export const plainly = (s: string) =>
	s.replace(/[\u0000-\u0008\u000b-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u2069\ufeff]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`);

/** The host an address goes to, cut as zn cuts it (url_out.hostOf), so both name the same one. */
export function hostOf(url: string): string {
	const rest = url.includes('://') ? url.slice(url.indexOf('://') + 3) : url;
	let host = rest.split(/[/?#]/)[0];
	host = host.slice(host.lastIndexOf('@') + 1);
	host = host.startsWith('[') ? host.slice(0, host.indexOf(']') + 1) : host.split(':')[0];
	host = host.replace(/\.+$/, '').toLowerCase();
	// letters that only look like others are shown in their plain form (xn--)
	if (/[^\x20-\x7e]/.test(host)) {
		try {
			return new URL(`http://${host}`).hostname;
		} catch {
			return plainly(host);
		}
	}
	return host;
}

// zn's own no to a link or a search, without asking: one plain sentence says why
const BLOCKED: Record<string, string> = {
	holds_key: 'The address looked like it holds a key.',
	carries_text: 'The address carried text from this chat.',
	unsure: 'Zinc was not sure about it. Name the site and it opens.'
};
const SEARCH_BLOCKED: Record<string, string> = {
	holds_key: 'The search looked like it holds a key.',
	carries_text: 'The search carried text from this chat.',
	unsure: 'Zinc was not sure about it. Say what to search for and it searches.'
};
export function blocked(t: ToolStep): string | undefined {
	if (t.waiting || t.ok !== false) return undefined;
	return (t.name === 'web_search' ? SEARCH_BLOCKED : BLOCKED)[t.reason ?? ''];
}

/** zn said no to it: by itself, because the person did, or nobody could be asked */
export const refused = (t: ToolStep) => !!blocked(t) || (!t.waiting && t.ok === false && /^(Denied|Blocked \(tainted)/.test(t.summary ?? ''));

export interface Question {
	title: string;
	/** a page: the whole address */
	address?: string;
	/** what would run */
	detail: [string, string][];
	/** why zn asks, in one line */
	why?: string;
	note?: string;
	yes: string;
	/** only where zn can remember it */
	always?: string;
	no: string;
	/** `show` choose: the pictures to pick from, each with its number and label */
	pictures?: { n: number; label: string; caption?: string; url?: string }[];
}

/** why it asks; nothing where the person chose to be asked */
function why(t: ToolStep): string | undefined {
	if (t.reason === 'holds_key') return 'The address or command seems to contain a key or password.';
	if (t.reason !== 'untrusted_text') return undefined;
	return kindOf(t.name) === 'fetch' ? "This address didn't come from you or from a search." : 'Zinc read text from the web before this, so it asks first.';
}

/** the card: zn's `scope` says which longer yes there is; without it, as before */
export function question(t: ToolStep): Question {
	if (t.showAsk) {
		return { title: plainly(t.showAsk.question), detail: [], yes: '', no: 'None of these', pictures: t.showAsk.options };
	}
	const q = card(t);
	const reason = why(t);
	if (t.scope) {
		q.always = t.scope === 'tool_in_chat' ? 'Always allow in this chat' : undefined;
		q.note = t.scope === 'site_in_chat' ? 'A yes holds for this site in this chat.' : undefined;
	}
	return reason ? { ...q, why: reason } : q;
}

function card(t: ToolStep): Question {
	const args = Object.entries((t.args ?? t.input ?? {}) as Record<string, unknown>)
		.filter(([k]) => k !== 'description')
		.map(([k, v]): [string, string] => [k, plainly(typeof v === 'string' ? v : JSON.stringify(v))]);
	const rest = (...shown: string[]) => args.filter(([k]) => !shown.includes(k));
	const kind = kindOf(t.name);
	const path = plainly(arg(t, 'path') || arg(t, 'name'));
	const always = 'Always allow in this chat';
	if (kind === 'fetch') {
		const url = arg(t, 'url');
		// zn keeps a yes for the site and never an "always", so there are two answers
		return { title: `Open ${hostOf(url) || 'this page'}?`, address: plainly(url), detail: rest('url'), note: 'A yes holds for this site in this chat.', yes: 'Open', no: "Don't open" };
	}
	if (t.name === 'web_search') return { title: 'Search the web for this?', detail: args, yes: 'Search', no: "Don't search" };
	if (kind === 'run') return { title: 'Run this code?', detail: args, yes: 'Run', always, no: "Don't run" };
	if (kind === 'write') return { title: `Write ${path || 'a file'}?`, detail: rest('path'), yes: 'Write', always, no: "Don't write" };
	if (kind === 'edit') return { title: `Change ${path || 'a file'}?`, detail: rest('path'), yes: 'Change', always, no: "Don't change" };
	if (kind === 'read') return { title: `Read ${path || 'a file'}?`, detail: rest('path', 'name'), yes: 'Read', always, no: "Don't read" };
	if (t.name === 'search_files') return { title: 'Search your files?', detail: args, yes: 'Search', always, no: "Don't search" };
	const words = (s: string) => s.replace(/_+/g, ' ').trim();
	const [, server, ...tool] = t.name.startsWith('mcp__') ? t.name.split('__') : [];
	const title = server ? `Let ${words(server)} do “${words(tool.join(' ')) || 'something'}”?` : `Allow ${words(t.name)}?`;
	return { title, detail: args, yes: 'Allow', always, no: "Don't allow" };
}
