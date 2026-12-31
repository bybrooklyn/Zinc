<script lang="ts">
	// ZInC: "Ask before each step" (key zincToolMode): Zinc waits for a yes before it acts.
	import { Label } from '#lib/llama-ui/components/ui/label/index.ts';
	import { Switch } from '#lib/llama-ui/components/ui/switch/index.ts';
	import { conversationsStore, settingsStore } from '#lib/stores/index.ts';
</script>

{#if conversationsStore.mode === 'full'}
	<div class="flex items-center justify-between gap-12">
		<div class="grid gap-1.5">
			<Label class="text-label" for="zinc-ask">Ask before each step</Label>
			<p class="text-caption text-muted-foreground">Zinc waits for your yes before it searches, runs code or changes a file.</p>
		</div>

		<Switch
			checked={settingsStore.config.zincToolMode === 'manual'}
			id="zinc-ask"
			onCheckedChange={(on) => settingsStore.updateConfig('zincToolMode', on ? 'manual' : 'auto')}
			size="md"
		/>
	</div>
{/if}
