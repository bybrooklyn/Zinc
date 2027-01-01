// ZInC: conversations live in zn (/zinc/conversations, docs/29). Without that API (an older
// zn) there is no history: one unsaved chat, plus the old UI's IndexedDB chats read-only.
import type { ChatMessageTimings, DatabaseConversation, DatabaseMessage, DatabaseMessageExtra, ToolStep } from '#lib/types/index.ts';
import { ROUTES } from '#lib/constants/index.ts';
import { AttachmentType, MessageRole } from '#lib/enums/index.ts';
import { download, json, probe, saveBlob } from '#lib/services/zn.service.ts';
import { localChats, markdown, matches, titleOf, type LocalChat } from './local.ts';
import { linearOld, OLD_ASKED, readOldChats, type OldChat } from '#lib/utils/old-chats.ts';
import { goto } from '#lib/utils/navigation.ts';
import { browser } from '$app/env';
import { resolve } from '$app/paths';
import { notices } from '#lib/components/app/notebook/notices.svelte.ts';
import { trouble } from '#lib/components/app/zinc/steps/errors.ts';

/** a message as zn stores it */
export interface ZnMessage {
	id: string;
	role: 'user' | 'assistant' | 'system';
	content: string;
	reasoning?: string;
	tools?: ToolStep[];
	attachments?: { id: string; name: string; kind: string }[];
	stats?: ChatMessageTimings;
	/** the reply's text per round (content is their join) */
	content_parts?: string[];
	/** a reply stored while running: the reattach stream replays it, if zn still runs it */
	streaming?: boolean;
}
interface ZnSummary {
	id: string;
	title: string;
	updated: number | string;
	messages: number;
	preview: string;
}

const ms = (t: number | string) =>
	typeof t === 'number' ? (t < 1e12 ? t * 1000 : t) : Date.parse(t) || Date.now();

/** zn's linear messages in the shape the components read */
export function toDbMessages(convId: string, list: ZnMessage[]): DatabaseMessage[] {
	return list.map((m, i) => ({
		children: list[i + 1] ? [list[i + 1].id] : [],
		content: m.content,
		convId,
		extra: m.attachments?.map((a) =>
			a.kind === 'image'
				? { base64Url: `./zinc/files/${encodeURIComponent(a.id)}`, name: a.name, type: AttachmentType.IMAGE }
				: { content: '', name: a.name, type: AttachmentType.TEXT }
		) as DatabaseMessageExtra[] | undefined,
		id: m.id,
		// a turn that failed while storing: its error name, in plain words (the live one is lost on reload)
		error: m.stats?.error ? { text: trouble(m.stats.error).text, detail: m.stats.error } : undefined,
		parent: i ? list[i - 1].id : null,
		parts: Array.isArray(m.content_parts) ? m.content_parts : undefined,
		reasoningContent: m.reasoning,
		role: m.role as DatabaseMessage['role'],
		timestamp: Date.now(),
		timings: m.stats,
		tools: m.tools,
		type: 'text'
	}));
}

class ConversationsStore {
	activeConversation = $state<DatabaseConversation | null>(null);
	activeMessages = $state<DatabaseMessage[]>([]);
	conversations = $state<DatabaseConversation[]>([]);
	isInitialized = $state(false);
	/** 'full': zn stores chats; 'legacy': an older zn without that API; 'local': zn refuses
	 *  this device, so they stay in this browser */
	mode = $state<'full' | 'legacy' | 'local'>('full');
	/** local chats read or made this visit (a running reply writes into these) */
	private local = new Map<string, LocalChat>();
	/** the old UI's chats in this browser, offered once for import */
	oldChats = $state<OldChat[]>([]);
	offerOldImport = $state(false);
	/** the active chat's reply stored while running, until the reattach stream takes over */
	partialId: string | null = null;
	private initPromise: Promise<void> | null = null;

	initialize(): Promise<void> {
		if (!browser) return Promise.resolve();
		this.initPromise ??= (async () => {
			const status = await probe('/zinc/conversations');
			// Zinc not there (or only a proxy): that says nothing about its kind, so ask again later
			const unheard = status < 0 || status >= 502;
			this.mode = status === 200 || unheard ? 'full' : status === 403 ? 'local' : 'legacy';
			if (this.mode === 'local')
				for (const c of await localChats.all().catch(() => [])) this.local.set(c.id, c);
			this.oldChats = await readOldChats();
			this.offerOldImport =
				this.mode === 'full' && this.oldChats.length > 0 && !localStorage.getItem(OLD_ASKED);
			await this.loadConversations();
			this.isInitialized = true;
			if (unheard) this.initPromise = null;
		})();
		return this.initPromise;
	}

	async loadConversations(query = ''): Promise<void> {
		if (this.mode === 'local') {
			const q = query.trim().toLowerCase();
			const list = [...this.local.values()]
				.filter((c) => matches(c, q))
				.map((c) => ({ ...c.conv }))
				.sort((a, b) => b.lastModified - a.lastModified);
			if (q) this.searchResults = list;
			else this.conversations = list;
			return;
		}
		if (this.mode === 'legacy') {
			this.conversations = this.oldChats.map(({ conv }) => ({ ...conv }));
			return;
		}
		try {
			const q = query.trim();
			const list = await json<ZnSummary[]>(`/zinc/conversations${q ? `?q=${encodeURIComponent(q)}` : ''}`);
			const convs = list.map((c) => ({ currNode: null, id: c.id, lastModified: ms(c.updated), name: c.title || c.preview || 'New chat' }));
			if (q) return void (this.searchResults = convs);
			this.conversations = convs;
		} catch (e) {
			console.error('Failed to load conversations:', e);
		}
	}

	/** results of the last search (the list itself stays whole) */
	searchResults = $state<DatabaseConversation[]>([]);

	async loadConversation(convId: string): Promise<boolean> {
		const kept = this.local.get(convId);
		if (kept) {
			this.activeConversation = this.conversations.find((c) => c.id === convId) ?? kept.conv;
			this.activeMessages = kept.messages;
			// back in the proxy, so that a reply still writing into it shows
			kept.messages = this.activeMessages;
			return true;
		}
		const old = this.mode === 'legacy' && this.oldChats.find((c) => c.conv.id === convId);
		if (old) {
			const c = linearOld(old);
			this.activeConversation = c.conv;
			this.activeMessages = c.messages;
			return true;
		}
		if (this.mode !== 'full') return false;
		try {
			const c = await json<{ id: string; title: string; messages: ZnMessage[] }>(
				`/zinc/conversations/${encodeURIComponent(convId)}`
			);
			this.activeConversation = this.conversations.find((x) => x.id === c.id) ?? {
				currNode: null,
				id: c.id,
				lastModified: Date.now(),
				name: c.title
			};
			this.activeMessages = toDbMessages(c.id, c.messages);
			this.partialId = c.messages.findLast((m) => m.streaming)?.id ?? null;
			return true;
		} catch (e) {
			console.error('Failed to load conversation:', e);
			return false;
		}
	}

	/** an empty conversation in zn (or a local one without the API) */
	async createConversation(name = ''): Promise<DatabaseConversation> {
		const id =
			this.mode === 'full'
				? (await json<{ id: string }>('/zinc/conversations', 'POST', name ? { title: name } : {})).id
				: `local-${Date.now().toString(36)}`;
		const conv = { currNode: null, id, lastModified: Date.now(), name };
		this.conversations = [conv, ...this.conversations];
		this.activeConversation = conv;
		this.activeMessages = [];
		if (this.mode === 'local') this.local.set(id, { id, conv: { ...conv }, messages: this.activeMessages });
		return conv;
	}

	/** local mode: write a chat to this browser */
	async save(convId: string, messages: DatabaseMessage[]): Promise<void> {
		const c = this.mode === 'local' ? this.local.get(convId) : undefined;
		if (!c) return;
		c.messages = messages;
		c.conv.lastModified = Date.now();
		if (!c.conv.name) this.applyTitle(convId, (c.conv.name = titleOf(messages)));
		try {
			await localChats.put($state.snapshot(c) as LocalChat);
		} catch {
			notices.say({ text: 'This chat couldn’t be saved in the browser.' });
		}
	}

	clearActiveConversation(): void {
		this.activeConversation = null;
		this.activeMessages = [];
	}

	async openNewChat(): Promise<void> {
		this.clearActiveConversation();
		await goto(resolve(ROUTES.START), { reset: false });
	}

	async deleteConversation(convId: string): Promise<void> {
		try {
			if (this.mode === 'full') await json(`/zinc/conversations/${encodeURIComponent(convId)}`, 'DELETE');
			if (this.local.delete(convId)) await localChats.delete(convId);
			this.conversations = this.conversations.filter((c) => c.id !== convId);
			if (this.activeConversation?.id === convId) await this.openNewChat();
		} catch (e) {
			notices.say({ text: 'Couldn’t delete the chat.', detail: (e as Error).message });
		}
	}

	async updateConversationName(convId: string, name: string): Promise<void> {
		if (this.mode === 'full') await json(`/zinc/conversations/${encodeURIComponent(convId)}`, 'PATCH', { title: name });
		this.applyTitle(convId, name);
		const c = this.local.get(convId);
		if (c) {
			c.conv.name = name;
			await localChats.put($state.snapshot(c) as LocalChat);
		}
	}

	/** a title from zn (its `title` event) or a rename */
	applyTitle(convId: string, name: string): void {
		for (const c of this.conversations) if (c.id === convId) c.name = name;
		if (this.activeConversation?.id === convId) this.activeConversation.name = name;
	}

	/** moves the conversation to the top after a turn */
	touch(convId: string): void {
		const c = this.conversations.find((x) => x.id === convId);
		if (!c) return;
		c.lastModified = Date.now();
		this.conversations = [c, ...this.conversations.filter((x) => x !== c)];
	}

	async downloadConversation(convId: string, format: 'json' | 'md' = 'json'): Promise<void> {
		const name = (this.conversations.find((c) => c.id === convId)?.name || 'conversation').replace(/[^\w -]+/g, '');
		const kept = this.local.get(convId);
		if (kept) {
			const c = $state.snapshot(kept) as LocalChat;
			const text = format === 'md' ? markdown(c) : JSON.stringify(c, null, 2);
			return saveBlob(new Blob([text]), `${name}.${format}`);
		}
		await download(`/zinc/conversations/${encodeURIComponent(convId)}/export?format=${format}`, `${name}.${format}`).catch(
			(e) => notices.say({ text: 'Couldn’t export the chat.', detail: (e as Error).message })
		);
	}

	/** an exported file (ours or upstream's) into zn; returns the new id */
	async importConversation(body: unknown): Promise<string | null> {
		const out = await json<{ id?: string }>('/zinc/conversations/import', 'POST', body);
		await this.loadConversations();
		return out?.id ?? null;
	}

	/** once: the old UI's chats into zn, then never ask again */
	async importOldChats(yes: boolean): Promise<void> {
		this.offerOldImport = false;
		localStorage.setItem(OLD_ASKED, '1');
		if (!yes) return;
		let failed = 0;
		for (const c of this.oldChats) await json('/zinc/conversations/import', 'POST', $state.snapshot(c)).catch(() => failed++);
		if (failed) notices.say({ text: `${failed} of ${this.oldChats.length} old chats couldn’t be imported.` });
		await this.loadConversations();
	}

	addMessageToActive(message: DatabaseMessage): void {
		this.activeMessages.push(message);
	}
}

export const conversationsStore = new ConversationsStore();
export { MessageRole };
