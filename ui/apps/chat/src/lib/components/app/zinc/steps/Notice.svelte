<script lang="ts">
	// Under a reply that did not come out whole: why, and one thing to do about it.
	import { chatStore } from '#lib/stores/index.ts';
	import type { DatabaseMessage } from '#lib/types/index.ts';
	import { cutWhy } from './cut.ts';

	let { message, isLast, isStreaming }: { message: DatabaseMessage; isLast: boolean; isStreaming: boolean } = $props();

	const why = $derived(isStreaming || message.error ? undefined : cutWhy(message));
</script>

{#if message.error}
	<div class="zs-notice zs-bad">
		<span>{message.error.text}</span>
		{#if isLast}<button class="zs-act" onclick={() => chatStore.retry(message)} type="button">Try again</button>{/if}
		{#if message.error.detail}
			<details>
				<summary>Details</summary>
				<code>{message.error.detail}</code>
			</details>
		{/if}
	</div>
{:else if why}
	<div class="zs-notice">
		<span>{why}</span>
		{#if isLast}<button class="zs-act" onclick={() => chatStore.sendMessage('continue')} type="button">Continue</button>{/if}
	</div>
{/if}
