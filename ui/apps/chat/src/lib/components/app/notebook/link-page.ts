// The page's own end of link.ts: how Zinc is asked, and what is read again when it is back.
import { onLost } from '#lib/services/zn.service.ts';
import { chatStore } from '#lib/stores/chat/index.svelte.ts';
import { conversationsStore } from '#lib/stores/conversations/index.svelte.ts';
import { serverStore } from '#lib/stores/llama-server.svelte.ts';
import { getAuthHeaders } from '#lib/utils/api-headers.ts';
import { serverUrl } from '#lib/utils/server-config.ts';
import { watcher } from './link.ts';

export function watchLink(): void {
	onLost(
		watcher({
			// any answer of its own is alive, a refused key too; a proxy's 502 is not
			alive: () => fetch(serverUrl('/health'), { headers: getAuthHeaders(), signal: AbortSignal.timeout(5000) }).then((r) => r.status < 502, () => false),
			back: () => {
				void serverStore.fetch();
				void conversationsStore.loadConversations();
				const id = conversationsStore.activeConversation?.id;
				if (id && !chatStore.isLoading && conversationsStore.activeMessages.length === 0) void conversationsStore.loadConversation(id);
			}
		})
	);
}
