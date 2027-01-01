// The terminal chat as another screen sees it: the events Tee writes (terminal_chat/events.zig)
// become items to draw, and a standing panel's questions become answers in its own words.
// Pure logic only; Remote.svelte owns the socket, the sign-in and the drawing.

export interface Choice { label: string; note?: string; first?: boolean; letter?: number }
export interface Question {
	head?: string; text: string; note?: string; also?: string; block?: string;
	choices: Choice[]; many?: boolean; other?: string; secret?: boolean; blank?: boolean;
}
export interface Standing { gen: number; questions: Question[] }
/** The API base for the page at `pathname`: /remote itself, or a `zn host` chat at
 * /s/<id>/remote, whose API lives under the same suffix. */
export function remoteBase(pathname: string): string {
	const p = pathname.replace(/\/+$/, '');
	return p.endsWith('/remote') ? p : '/remote';
}

export interface RemoteState { seq: number; busy: boolean; project?: string; branch?: string; standing: Standing | null }
export interface Snapshot extends RemoteState { events: Record<string, unknown>[] }

export type Block =
	| { kind: 'thinking'; text: string }
	| { kind: 'text'; text: string }
	| { kind: 'tool'; id: string; name: string; args: string };

export type Item =
	| { kind: 'user'; text: string }
	| { kind: 'note'; text: string; error: boolean }
	| { kind: 'assistant'; blocks: Block[]; done: boolean }
	| { kind: 'step'; text: string; state: 'live' | 'ok' | 'fail'; ms?: number; show?: string }
	| { kind: 'diff'; what: string; diff: string }
	| { kind: 'ask'; id: number; label: string; text: string; answered?: string }
	| { kind: 'stopped' };

type Ev = Record<string, unknown>;
const str = (v: unknown) => (typeof v === 'string' ? v : '');
const obj = (v: unknown): Ev => (v && typeof v === 'object' ? (v as Ev) : {});

function assistantOf(items: Item[]): Extract<Item, { kind: 'assistant' }> {
	const last = items[items.length - 1];
	if (last?.kind === 'assistant' && !last.done) return last;
	const mine: Extract<Item, { kind: 'assistant' }> = { kind: 'assistant', blocks: [], done: false };
	items.push(mine);
	return mine;
}
function blockAt(mine: Extract<Item, { kind: 'assistant' }>, index: number, make: () => Block): Block {
	mine.blocks[index] ??= make();
	return mine.blocks[index];
}

/** One event onto the items. Mutates `items` (the component holds it as $state). */
export function applyEvent(items: Item[], raw: unknown): void {
	const ev = obj(raw);
	switch (ev.type) {
		case 'zinc.user':
			items.push({ kind: 'user', text: str(ev.line) });
			return;
		case 'zinc.note':
			items.push({ kind: 'note', text: str(ev.line), error: false });
			return;
		case 'zinc.error':
			items.push({ kind: 'note', text: str(ev.line), error: true });
			return;
		case 'zinc.stop':
			items.push({ kind: 'stopped' });
			return;
		case 'message_start':
			items.push({ kind: 'assistant', blocks: [], done: false });
			return;
		case 'content_block_start': {
			const cb = obj(ev.content_block);
			const index = typeof ev.index === 'number' ? ev.index : 0;
			blockAt(assistantOf(items), index, () =>
				cb.type === 'tool_use'
					? { kind: 'tool', id: str(cb.id), name: str(cb.name), args: '' }
					: cb.type === 'thinking'
						? { kind: 'thinking', text: str(cb.thinking) }
						: { kind: 'text', text: str(cb.text) }
			);
			return;
		}
		case 'content_block_delta': {
			const d = obj(ev.delta);
			const index = typeof ev.index === 'number' ? ev.index : 0;
			const mine = assistantOf(items);
			if (d.type === 'thinking_delta') {
				const b = blockAt(mine, index, () => ({ kind: 'thinking', text: '' }));
				if (b.kind === 'thinking') b.text += str(d.thinking);
			} else if (d.type === 'text_delta') {
				const b = blockAt(mine, index, () => ({ kind: 'text', text: '' }));
				if (b.kind === 'text') b.text += str(d.text);
			} else if (d.type === 'input_json_delta') {
				const b = blockAt(mine, index, () => ({ kind: 'tool', id: '', name: '', args: '' }));
				if (b.kind === 'tool') b.args += str(d.partial_json);
			}
			return;
		}
		case 'message_stop': {
			const last = items[items.length - 1];
			if (last?.kind === 'assistant') last.done = true;
			return;
		}
		case 'zinc.tool_start':
			items.push({ kind: 'step', text: str(ev.line), state: 'live' });
			return;
		case 'zinc.tool_end': {
			const end: Extract<Item, { kind: 'step' }> = {
				kind: 'step', text: str(ev.line), state: ev.ok === false ? 'fail' : 'ok',
				ms: typeof ev.ms === 'number' ? ev.ms : undefined, show: str(ev.show) || undefined
			};
			const last = items[items.length - 1];
			// the start line and its end are one step
			if (last?.kind === 'step' && last.state === 'live' && (last.text === '' || end.text !== '')) items[items.length - 1] = end;
			else items.push(end);
			return;
		}
		case 'zinc.diff':
			items.push({ kind: 'diff', what: str(ev.what), diff: str(ev.diff) });
			return;
		case 'zinc.ask': {
			const id = typeof ev.id === 'number' ? ev.id : 0;
			if (ev.kind === 'permission') {
				const q = obj(ev.question);
				items.push({ kind: 'ask', id, label: 'Permission', text: str(q.text) || str(ev.tool) });
			} else {
				const qs = (Array.isArray(ev.questions) ? ev.questions : []).map((q) => str(obj(q).text)).filter(Boolean);
				items.push({ kind: 'ask', id, label: 'Question', text: qs.join(' ') });
			}
			return;
		}
		case 'zinc.answered': {
			const id = typeof ev.id === 'number' ? ev.id : 0;
			const item = [...items].reverse().find((i) => i.kind === 'ask' && i.id === id);
			if (!item || item.kind !== 'ask') return;
			if (typeof ev.answer === 'string') item.answered = ev.answer || 'done';
			else if (Array.isArray(ev.answers)) item.answered = ev.answers.map((a) => (a === '' ? 'a hidden answer' : str(a))).join(', ') || 'done';
			else item.answered = 'no answer';
			return;
		}
		default:
			return; // content_block_stop, message_delta, and anything unknown: nothing to draw
	}
}

/** A snapshot's kept events, in order, as they stand when the screen joins. */
export function replay(events: unknown[]): Item[] {
	const items: Item[] = [];
	for (const ev of events) applyEvent(items, ev);
	return items;
}

export const isCode = (s: string) => /^\d{6}$/.test(s);

/** What a tool block's args say, in one short piece: its path, command or query when it has one. */
export function argsHint(args: string): string {
	try {
		const a = obj(JSON.parse(args));
		for (const k of ['path', 'command', 'cmd', 'query', 'url', 'file']) {
			const v = str(a[k]).trim();
			if (v) return v.split('\n')[0].slice(0, 80);
		}
	} catch { /* not JSON (yet): the name alone stands */ }
	return '';
}

export interface Pick { choices: number[]; typed: string; blank: boolean }

/** One question's answer in the panel's own words: a choice's label, labels joined with
 * ", " for one that takes many, or what was typed for "other" (composer/questions.zig). */
export function answerFor(q: Question, pick: Pick): string | null {
	const labels = pick.choices.map((i) => q.choices[i]?.label).filter((l): l is string => !!l);
	const typed = pick.typed;
	if (q.many) {
		const parts = [...labels];
		if (typed.length > 0) parts.push(typed);
		if (parts.length > 0) return parts.join(', ');
		return pick.blank && q.blank ? '' : null;
	}
	if (typed.length > 0) return typed;
	if (labels.length > 0) return labels[0];
	return pick.blank && q.blank ? '' : null;
}

/** Every question's answer, or null while any one is still open. */
export function answersFor(questions: Question[], picks: Pick[]): string[] | null {
	const out: string[] = [];
	for (let i = 0; i < questions.length; i++) {
		const a = answerFor(questions[i], picks[i] ?? { choices: [], typed: '', blank: false });
		if (a === null) return null;
		out.push(a);
	}
	return out;
}

export const msText = (ms: number | undefined) =>
	ms === undefined ? '' : ms < 1000 ? `${Math.round(ms)} ms` : `${(ms / 1000).toFixed(ms < 10000 ? 1 : 0)} s`;
