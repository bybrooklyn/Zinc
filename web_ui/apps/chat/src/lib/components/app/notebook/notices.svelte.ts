// What the page has to tell: one plain line above the message field, never a box over the chat.
export interface Notice {
	key: string;
	text: string;
	/** the browser's or server's own words, only behind a click */
	detail?: string;
	action?: { label: string; run: () => void };
	/** stays until it no longer holds */
	stays?: boolean;
}

const MS = 6000;

class Notices {
	private list = $state.raw<Notice[]>([]);
	private timers = new Map<string, ReturnType<typeof setTimeout>>();

	/** the newest one, but what stays comes first */
	get now(): Notice | undefined {
		return this.list.findLast((n) => n.stays) ?? this.list.at(-1);
	}
	say(n: Omit<Notice, 'key'> & { key?: string }): void {
		const key = n.key ?? n.text;
		this.clear(key);
		this.list = [...this.list, { ...n, key }];
		if (!n.stays) this.timers.set(key, setTimeout(() => this.clear(key), MS));
	}
	clear(key: string): void {
		clearTimeout(this.timers.get(key));
		this.list = this.list.filter((n) => n.key !== key);
	}
}

export const notices = new Notices();
