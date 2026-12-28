<script lang="ts">
	// Under a reply that did not come out whole: why, and one thing to do about it.
	import { Button } from '#lib/llama-ui/components/ui/button/index.ts';
	import { chatStore } from '#lib/stores/index.ts';
	import type { DatabaseMessage } from '#lib/types/index.ts';
	import { cutWhy } from './cut.ts';

	let { message, isLast, isStreaming }: { message: DatabaseMessage; isLast: boolean; isStreaming: boolean } = $props();

	const why = $derived(isStreaming || message.error ? undefined : cutWhy(message));
</script>

{#if message.error}
	<div class="zs-notice zs-bad" role="alert">
		<span>{message.error.text}</span>
		{#if isLast}<Button onclick={() => chatStore.retry(message)} size="sm" variant="outline">Try again</Button>{/if}
		{#if message.error.detail}
			<details>
				<summary>What the server said</summary>
				<code>{message.error.detail}</code>
			</details>
		{/if}
	</div>
{:else if why}
	<div class="zs-notice">
		<span>{why}</span>
		{#if isLast}<Button onclick={() => chatStore.sendMessage('continue')} size="sm" variant="outline">Continue</Button>{/if}
	</div>
{/if}
