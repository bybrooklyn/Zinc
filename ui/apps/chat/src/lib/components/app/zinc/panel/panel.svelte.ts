// The file beside the chat: which one, and in which chats it was closed by hand.
const KEY = 'zincPanelClosed';
export const OUTPUT = '\0output';
/** a screen this wide has room for a file beside the chat */
export const WIDE = 1200;

function load(): Set<string> {
	try {
		return new Set(JSON.parse(localStorage.getItem(KEY) ?? '[]'));
	} catch {
		return new Set();
	}
}

class Panel {
	/** the chat it is open for */
	chat = $state<string | null>(null);
	active = $state('');
	private closed = typeof localStorage === 'undefined' ? new Set<string>() : load();
	/** the reader picked a tab: it stays until another file is written */
	private written = '';

	open(chat: string, path: string): void {
		this.chat = chat;
		this.active = path;
		if (this.closed.delete(chat)) this.save();
	}
	show(path: string): void {
		this.active = path;
	}
	close(): void {
		if (this.chat) {
			this.closed.add(this.chat);
			this.save();
		}
		this.chat = null;
	}
	/** Zinc writes `path`: open by itself on a wide screen, unless closed for this chat */
	follow(chat: string, path: string, look: string): void {
		if (look === 'midnight' || window.innerWidth < WIDE || this.closed.has(chat)) return;
		if (this.chat === chat && this.written === path) return;
		this.written = path;
		this.chat = chat;
		this.active = path;
	}
	private save(): void {
		try {
			localStorage.setItem(KEY, JSON.stringify([...this.closed].slice(-200)));
		} catch {
			// storage off: closed for this visit
		}
	}
}

export const panel = new Panel();
