import { draftMessagesStore } from '#lib/stores/index.ts';
import { afterNavigate, beforeNavigate } from '$app/navigation';
import { onMount } from 'svelte';

interface UseDraftMessagesOptions {
	getChatId: () => string | undefined;
	getMessage: () => string;
	getFiles: () => ChatUploadedFile[];
	setMessage: (message: string) => void;
	setFiles: (files: ChatUploadedFile[]) => void;
}

export function useDraftMessages(options: UseDraftMessagesOptions) {
	onMount(() => {
		const chatId = options.getChatId();
		const draft = draftMessagesStore.getDraftMessage(chatId);
		if (draft.message || draft.files.length > 0) {
			options.setMessage(draft.message);
			options.setFiles(draft.files);
		}
	});

	let left = '';
	beforeNavigate(() => {
		const chatId = options.getChatId();
		left = options.getMessage();
		draftMessagesStore.saveDraftMessage(chatId, left, options.getFiles());
	});

	afterNavigate((navigation) => {
		if (navigation?.from != null) {
			const chatId = options.getChatId();
			const draft = draftMessagesStore.getDraftMessage(chatId);
			// what was typed while the page changed stays, after the draft
			const now = options.getMessage();
			const typed = now === left ? '' : now.startsWith(left) ? now.slice(left.length) : now;
			options.setMessage(draft.message + typed);
			options.setFiles(draft.files);
		}
	});

	function clearDraft() {
		const chatId = options.getChatId();
		draftMessagesStore.clearDraftMessage(chatId);
	}

	return { clearDraft };
}
