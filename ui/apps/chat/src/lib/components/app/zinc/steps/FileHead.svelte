<script lang="ts">
	// A file's name over its text: opens beside the chat.
	import { panel } from '../panel/panel.svelte.ts';
	import { conversationsStore } from '#lib/stores/index.ts';

	interface Props {
		path: string;
		added?: number;
		removed?: number;
		writing?: boolean;
		note?: string;
	}
	let { added, note, path, removed, writing = false }: Props = $props();
</script>

<div class="zs-head">
	<button class="zs-file" onclick={() => panel.open(conversationsStore.activeConversation?.id ?? '', path)} title="Open {path}" type="button">{path || 'file'}</button>
	<span class="zs-meta">
		{#if writing}writing{:else}
			{#if added !== undefined}<span class="zs-plus">+{added}</span>{/if}
			{#if removed}<span class="zs-minus">−{removed}</span>{/if}
			{#if added !== undefined && !removed}<span class="sr-only">lines added</span>{/if}
			{note ?? ''}
		{/if}
	</span>
</div>
