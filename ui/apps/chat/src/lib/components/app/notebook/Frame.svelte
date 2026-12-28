<script lang="ts">
	// The notebook: the list on the darkest ground, the conversation on a lighter sheet with one
	// round corner, and the chat's files on a second sheet beside it.
	import type { Snippet } from 'svelte';
	import FilePanel from '../zinc/panel/FilePanel.svelte';
	import { deviceStore, uiStore } from '#lib/stores/index.ts';
	import Icon from './Icon.svelte';
	import Sidebar from './Sidebar.svelte';
	import './notebook.css';
	import './frame.css';
	import './composer.css';

	let { children }: { children: Snippet } = $props();
</script>

<div class="nb-frame">
	<Sidebar />
	<div class="nb-sheet">
		{#if deviceStore.isMobile}
			<header class="nb-top">
				<button aria-label="Open navigation" onclick={() => (uiStore.isSidebarExpanded = true)} type="button"><Icon name="zinc" /><span>Zinc</span></button>
			</header>
		{/if}
		{@render children()}
	</div>
	<FilePanel />
</div>
