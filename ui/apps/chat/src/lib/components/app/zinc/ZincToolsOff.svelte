<script lang="ts">
	// Zinc: said only while the saved setting is off; the button is the user's own yes.
	import { Button } from '#lib/llama-ui/components/ui/button/index.ts';
	import { conversationsStore, settingsStore } from '#lib/stores/index.ts';
</script>

{#if conversationsStore.mode === 'full' && settingsStore.toolsOff}
	<div class="flex items-center justify-between gap-12">
		<p class="text-caption text-muted-foreground">Tools are off: Zinc can't search, run code or write files.</p>
		<Button onclick={() => settingsStore.turnToolsOn()} size="sm" variant="outline">Turn on</Button>
	</div>
{/if}
