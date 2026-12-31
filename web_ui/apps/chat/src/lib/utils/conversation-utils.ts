// ZInC: pick an exported chat (ours or upstream's, one or a list) and import it into zn.
import { conversationsStore } from '#lib/stores/conversations/index.svelte.ts';
import { goto } from '#lib/utils/navigation.ts';
import { RouterService } from '#lib/services/router.service.ts';

/** `failed` says why nothing came in, where the import was asked */
export function importConversationFile(failed: (why: string) => void = () => {}): void {
	const input = document.createElement('input');
	input.type = 'file';
	input.accept = '.json,application/json';
	input.onchange = async () => {
		failed('');
		const file = input.files?.[0];
		if (!file) return;
		try {
			const data = JSON.parse(await file.text());
			let last: string | null = null;
			for (const item of Array.isArray(data) ? data : [data]) last = await conversationsStore.importConversation(item);
			if (last) await goto(RouterService.chat(last));
		} catch (e) {
			failed((e as Error).message);
		}
	};
	input.click();
}
