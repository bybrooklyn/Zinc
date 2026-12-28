<script lang="ts">
	// The owner's own message: a bubble on the right. Its look lives only here.
	import { ChatAttachmentsList, MarkdownContent } from '#lib/components/app/index.ts';
	import { settingsStore } from '#lib/stores/index.ts';
	import type { DatabaseMessageExtra } from '#lib/types/index.ts';
	import type { Snippet } from 'svelte';

	let { content, attachments = [], dim = false, children }: { content: string; attachments?: DatabaseMessageExtra[]; dim?: boolean; /** what stands under the bubble */ children?: Snippet } = $props();
</script>

<div class={['nb-mine', dim && 'nb-dimmed']}>
	{#if attachments.length}
		<ChatAttachmentsList {attachments} imageHeight="max-h-40" imageWidth="w-auto max-w-full" readonly />
	{/if}
	{#if content.trim()}
		<div class={['nb-bubble', settingsStore.config.renderUserContentAsMarkdown && 'nb-md']}>{#if settingsStore.config.renderUserContentAsMarkdown}<MarkdownContent class="markdown-user-content" {content} />{:else}{content}{/if}</div>
	{/if}
	{@render children?.()}
</div>
