// Chats of a device zn will not store for (403): kept in this browser's IndexedDB.
import type { DatabaseConversation, DatabaseMessage } from '#lib/types/database.d.ts';

export interface LocalChat {
	id: string;
	conv: DatabaseConversation;
	messages: DatabaseMessage[];
}

const DB = 'zinc-local-chats';

function open(): Promise<IDBDatabase> {
	return new Promise((ok, no) => {
		const r = indexedDB.open(DB, 1);
		r.onupgradeneeded = () => r.result.createObjectStore('chats', { keyPath: 'id' });
		r.onsuccess = () => ok(r.result);
		r.onerror = () => no(r.error);
	});
}

async function run<T>(mode: IDBTransactionMode, f: (s: IDBObjectStore) => IDBRequest<T>): Promise<T> {
	const db = await open();
	try {
		return await new Promise<T>((ok, no) => {
			const t = db.transaction('chats', mode);
			const r = f(t.objectStore('chats'));
			t.oncomplete = () => ok(r.result);
			t.onerror = t.onabort = () => no(t.error);
		});
	} finally {
		db.close();
	}
}

export const localChats = {
	all: () => run<LocalChat[]>('readonly', (s) => s.getAll()),
	put: (c: LocalChat) => run('readwrite', (s) => s.put(c)),
	delete: (id: string) => run('readwrite', (s) => s.delete(id))
};

export const titleOf = (messages: DatabaseMessage[]) => messages.find((m) => m.role === 'user')?.content.trim().split('\n')[0].slice(0, 60) ?? '';

export const matches = (c: LocalChat, q: string) => !q || c.conv.name.toLowerCase().includes(q) || c.messages.some((m) => m.content.toLowerCase().includes(q));

export function markdown(c: LocalChat): string {
	return `# ${c.conv.name}\n\n` + c.messages.map((m) => `**${m.role}**: ${m.content}`).join('\n\n') + '\n';
}
