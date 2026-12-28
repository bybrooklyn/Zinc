<script lang="ts">
	// A reply: the model's reasoning, then what it said and did in order, the files it made,
	// its sources, and a line saying what it does now.
	import ChatMessageReasoningBlock from '../../ChatMessageReasoningBlock.svelte';
	import { ChatMessageSources } from '#lib/components/app/index.ts';
	import ActivityLine from '#lib/components/app/zinc/steps/ActivityLine.svelte';
	import FileList from '#lib/components/app/zinc/steps/FileList.svelte';
	import Notice from '#lib/components/app/zinc/steps/Notice.svelte';
	import Timeline from '#lib/components/app/zinc/steps/Timeline.svelte';
	import { SETTINGS_KEYS } from '#lib/constants/index.ts';
	import { cited } from '#lib/components/app/zinc/steps/cites.ts';
	import { conversationsStore, settingsStore } from '#lib/stores/index.ts';
	import type { DatabaseMessage } from '#lib/types/index.ts';

	interface Props {
		message: DatabaseMessage;
		/** this is the reply streaming now */
		isStreaming?: boolean;
		isLast?: boolean;
	}

	let { isLast = false, isStreaming = false, message }: Props = $props();

	let reasoningOpen = $state<boolean | undefined>(undefined);
	const showWorkInProgress = $derived(
		Boolean(settingsStore.config[SETTINGS_KEYS.SHOW_WORK_IN_PROGRESS])
	);
	const reasoning = $derived(message.reasoningContent ?? '');
	const thinking = $derived(isStreaming && !!reasoning && !message.content && !message.tools?.length);
	// a later answer may cite an earlier turn's pages
	const known = $derived(
		conversationsStore.activeMessages
			.slice(0, conversationsStore.activeMessages.indexOf(message) + 1)
			.flatMap((m) => (m.tools ?? []).flatMap((t) => t.sources ?? []))
	);
	const sources = $derived(cited(message.content, known));
</script>

<div class="assistant-response">
	{#if reasoning}
		<ChatMessageReasoningBlock
			attachments={message.extra}
			isStreaming={thinking}
			onToggle={() => (reasoningOpen = !(reasoningOpen ?? showWorkInProgress))}
			open={reasoningOpen ?? showWorkInProgress}
			section={{ content: reasoning, pending: thinking }}
		/>
	{/if}

	<Timeline {isStreaming} {message} sources={known} />

	{#if !isStreaming && message.tools?.length}
		<FileList steps={message.tools} />
	{/if}

	{#if sources.length && !isStreaming}
		<ChatMessageSources {sources} />
	{/if}

	<Notice {isLast} {isStreaming} {message} />

	{#if isStreaming}
		<ActivityLine hasStep={(message.tools ?? []).some((t) => t.ok === undefined)} />
	{/if}
</div>

<style>
	.assistant-response {
		display: flex;
		flex-direction: column;
		gap: 0.75rem;
		width: 100%;
	}

	.assistant-response > :global(*) {
		min-width: 0;
	}
</style>
