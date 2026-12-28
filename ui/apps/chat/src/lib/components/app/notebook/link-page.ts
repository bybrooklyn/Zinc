// The page's own end of link.ts: how Zinc is asked, and what is read again when it is back.
import { alive, onLost } from '#lib/services/zn.service.ts';
import { chatStore } from '#lib/stores/chat/index.svelte.ts';
import { conversationsStore } from '#lib/stores/conversations/index.svelte.ts';
import { serverStore } from '#lib/stores/llama-server.svelte.ts';
import { watcher } from './link.ts';

export function watchLink(): void {
	onLost(
		watcher({
			alive,
			back: () => {
				void serverStore.fetch();
				void conversationsStore.loadConversations();
				const id = conversationsStore.activeConversation?.id;
				if (id && !chatStore.isLoading && conversationsStore.activeMessages.length === 0) void conversationsStore.loadConversation(id);
			}
		})
	);
}
