<script lang="ts">
	// ZInC: chats live in zn: an exported chat (ours or upstream's) imports into it, and each chat
	// exports from its menu in the sidebar.
	import SettingsChatImportExportSection from './SettingsChatImportExportSection.svelte';
	import { Upload } from '@lucide/svelte';
	import { importConversationFile } from '#lib/utils/index.ts';
	import { fade } from 'svelte/transition';

	let failed = $state('');
</script>

<div in:fade={{ duration: 150 }} class="space-y-10">
	<SettingsChatImportExportSection
		buttonText="Import a chat"
		description="A chat exported from this app, or from the llama.cpp chat app, as JSON."
		IconComponent={Upload}
		onclick={() => importConversationFile((why) => (failed = why))}
		title="Import"
	/>

	{#if failed}
		<p class="text-body-sm text-muted-foreground" role="status">That file couldn’t be imported. <span class="opacity-70">{failed}</span></p>
	{/if}

	<div class="grid gap-1">
		<h4 class="mt-0 mb-2 text-label">Export</h4>
		<p class="text-body-sm text-muted-foreground">Each chat exports from its menu in the sidebar, as JSON or Markdown.</p>
	</div>
</div>
