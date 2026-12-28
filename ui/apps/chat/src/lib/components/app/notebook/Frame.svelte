<script lang="ts">
	// The notebook: the list on the darkest ground, the conversation on a lighter sheet with one
	// round corner, and the chat's files on a second sheet beside it.
	import type { Snippet } from 'svelte';
	import FilePanel from '../zinc/panel/FilePanel.svelte';
	import { pushState } from '$app/navigation';
	import { page } from '$app/state';
	import { deviceStore, uiStore } from '#lib/stores/index.ts';
	import Icon from './Icon.svelte';
	import Sidebar from './Sidebar.svelte';
	import SideGrip from './SideGrip.svelte';
	import { startChat } from './field.ts';
	import { watchLink } from './link-page.ts';
	import './notebook.css';
	import './frame.css';
	import './composer.css';
	import './dialogs.css';

	let { children }: { children: Snippet } = $props();
	watchLink();

	// on a phone the open list is a step in the history, so back closes it
	function openList() {
		uiStore.isSidebarExpanded = true;
		pushState('', { ...page.state, nbList: true });
	}
	let listed = false;
	$effect(() => {
		const now = !!(page.state as { nbList?: boolean }).nbList;
		if (listed && !now) uiStore.isSidebarExpanded = false;
		listed = now;
	});
</script>

<div class="nb-frame" style:--nb-side={uiStore.sidebarWidth ? `${uiStore.sidebarWidth}px` : undefined}>
	<Sidebar />
	{#if !deviceStore.isMobile}<SideGrip />{/if}
	<div class="nb-sheet">
		{#if deviceStore.isMobile}
			<header class="nb-top">
				<button aria-label="Open navigation" onclick={openList} type="button"><Icon name="panel" /></button>
				<span>Zinc</span>
				<button aria-label="New chat" onclick={startChat} type="button"><Icon name="new" /></button>
			</header>
		{/if}
		{@render children()}
	</div>
	<FilePanel />
</div>
