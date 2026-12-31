// Messages written while a turn runs: each waits for its own chat's turn to end. The
// server cannot take one into a running turn yet, so the page holds it.
export interface Held {
	id: string;
	text: string;
	/** read back from storage, and no turn has been seen running since */
	restored?: boolean;
}

export type Queues = Record<string, Held[]>;

/** how the chat on screen stands: `bad` is stopped or failed */
export type Turn = 'running' | 'ok' | 'bad';

const KEY = 'zincHeld';

export function load(store: Pick<Storage, 'getItem'>): Queues {
	try {
		const all = JSON.parse(store.getItem(KEY) ?? '{}') as Queues;
		return Object.fromEntries(Object.entries(all).map(([c, q]) => [c, q.map((h) => ({ ...h, restored: true }))]));
	} catch {
		return {};
	}
}

export function save(store: Pick<Storage, 'setItem'>, q: Queues): void {
	try {
		store.setItem(KEY, JSON.stringify(Object.fromEntries(Object.entries(q).filter(([, l]) => l.length).map(([c, l]) => [c, l.map(({ id, text }) => ({ id, text }))]))));
	} catch {
		// storage off: held for this visit
	}
}

export type Step =
	| { do: 'wait' }
	| { do: 'send'; next: Held; rest: Held[] }
	| { do: 'back'; text: string };

/** what happens to a chat's held messages now; they leave one by one, in order */
export function decide(q: Held[], turn: Turn): Step {
	const first = q[0];
	if (!first || turn === 'running') return { do: 'wait' };
	// after a reload with nothing running, nothing is sent by itself
	if (turn === 'bad' || first.restored) return { do: 'back', text: q.map((h) => h.text).join('\n\n') };
	return { do: 'send', next: first, rest: q.slice(1) };
}

/** a turn is running: what was read back belongs to it */
export const seen = (q: Held[]): Held[] => (q.some((h) => h.restored) ? q.map(({ id, text }) => ({ id, text })) : q);
