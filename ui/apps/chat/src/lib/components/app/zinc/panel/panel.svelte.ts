import './anchor';
// The file beside the chat: which one, and in which chats it was closed by hand.
const KEY = 'zincPanelClosed';
export const OUTPUT = '\0output';
/** a screen this wide has room for a file beside the chat */
const WIDE = 1300;
/** a file longer than this opens beside the chat while it is written */
export const LONG = 40;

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
	/** a place to bring into view; a new object every time it is asked for */
	jump = $state.raw<{ line: number }>();
	/** asked for under Files: build output is listed too */
	all = $state(false);
	private closed = typeof localStorage === 'undefined' ? new Set<string>() : load();
	/** the file last written */
	private written = '';
	/** the chat whose reader picked a file: it stays */
	private picked = '';

	open(chat: string, path: string, line?: number): void {
		this.jump = line === undefined ? undefined : { line };
		this.chat = chat;
		this.active = path;
		this.all = !path;
		this.picked = chat;
		if (this.closed.delete(chat)) this.save();
	}
	show(path: string): void {
		this.active = path;
		this.jump = undefined;
		this.picked = this.chat ?? '';
	}
	close(): void {
		if (this.chat) {
			this.closed.add(this.chat);
			this.save();
		}
		this.chat = null;
	}
	/** Zinc writes `path`: open by itself on a wide screen, unless closed for this chat */
	follow(chat: string, path: string, lines: number): void {
		if (lines <= LONG || window.innerWidth < WIDE || this.closed.has(chat)) return;
		if (this.chat === chat && this.picked === chat) return;
		if (this.chat === chat && this.written === path) return;
		this.written = path;
		this.all = false;
		this.jump = undefined;
		this.chat = chat;
		this.active = path;
	}
	/** the reply is over: back to its main file, unless the reader picked one */
	settle(chat: string, main: string | undefined): void {
		if (main && this.chat === chat && this.picked !== chat && this.active !== OUTPUT) this.active = main;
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
