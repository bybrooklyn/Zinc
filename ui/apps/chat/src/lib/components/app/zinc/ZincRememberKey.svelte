<script lang="ts">
	// ZInC: whether the API key outlives the tab.
	import { Switch } from '#lib/llama-ui/components/ui/switch/index.ts';
	import { settingsStore } from '#lib/stores/index.ts';
</script>

<label class="flex cursor-pointer items-center gap-3 py-2 text-left">
	<span class="flex min-w-0 flex-1 flex-col text-body-sm">
		Remember on this device
		<span class="text-caption text-muted-foreground">The key is then kept unencrypted in this browser.</span>
	</span>
	<Switch
		aria-label="Remember on this device"
		checked={settingsStore.config.apiKeyRemember === true}
		onCheckedChange={(on) => settingsStore.updateConfig('apiKeyRemember', on)}
		size="md"
	/>
</label>
