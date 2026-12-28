// Zinc stopped answering: say so once, look again every 2 s, and catch up when it is back.
import { notices } from './notices.svelte.ts';

const KEY = 'link';
export const EVERY_MS = 2000;
export const GONE_MS = 20_000;

export interface Link {
	alive: () => Promise<boolean>;
	back: () => void;
}

export function watcher({ alive, back }: Link, say = notices, wait = (ms: number) => new Promise<void>((r) => setTimeout(r, ms)), now = Date.now) {
	let since = 0;
	let looking: Promise<void> | undefined;
	async function look() {
		let gone = false;
		for (;;) {
			await wait(EVERY_MS);
			if (await alive()) break;
			if (!gone && now() - since >= GONE_MS) {
				gone = true;
				say.say({ key: KEY, text: 'Zinc isn’t running.', stays: true, action: { label: 'Try again', run: () => void retry() } });
			}
		}
		say.clear(KEY);
		looking = undefined;
		back();
	}
	async function retry() {
		if (await alive()) {
			say.clear(KEY);
			back();
		}
	}
	return (): Promise<void> => {
		if (!looking) {
			since = now();
			say.say({ key: KEY, text: 'Zinc isn’t answering. Trying again…', stays: true });
			looking = look();
		}
		return looking;
	};
}
