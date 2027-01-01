<script lang="ts">
	import '../app.css';
	import * as Tooltip from '#lib/llama-ui/components/ui/tooltip/index.ts';
	import Frame from '#lib/components/app/notebook/Frame.svelte';
	import Remote from '#lib/components/app/remote/Remote.svelte';
	import Host from '#lib/components/app/remote/Host.svelte';
	import { remoteBase } from '#lib/components/app/remote/remote.ts';
	import { ZincImportOld } from '#lib/components/app/index.ts';
	import { TOOLTIP_DELAY_DURATION } from '#lib/constants/index.ts';
	import { useKeyboardShortcuts } from '#lib/hooks/use-keyboard-shortcuts.svelte.ts';
	import { RouterService } from '#lib/services/router.service.ts';
	import { conversationsStore, deviceStore, settingsStore } from '#lib/stores/index.ts';
	import { initStores } from '#lib/stores/init.ts';
	import { goto, syncLinkHistoryMode } from '#lib/utils/navigation.ts';
	import { page } from '$app/state';
	import { ModeWatcher } from 'mode-watcher';
	import { onMount } from 'svelte';

	let { children } = $props();

	// the terminal chat's own server (remote_srv.zig) serves this app at /remote, and
	// `zn host` serves it at /s/<id>/remote (a chat it started) and /host (its projects):
	// at those paths the page stands alone, with none of the Frame around it
	let remote = $state(false);
	let host = $state(false);
	onMount(() => {
		const p = window.location.pathname;
		remote = p === '/remote' || p === '/remote/' || remoteBase(p) !== '/remote';
		host = p === '/host' || p === '/host/';
	});

	// store startup, ordered explicitly instead of import side effects
	void initStores();

	function navigateToConversation(direction: -1 | 1) {
		const allConvs = conversationsStore.conversations;
		if (allConvs.length === 0) return;
		const currentId = page.params.id;
		if (!currentId) {
			goto(RouterService.chat(allConvs[direction === 1 ? 0 : allConvs.length - 1].id));
			return;
		}
		const idx = allConvs.findIndex((c) => c.id === currentId);
		if (idx === -1) return;
		const targetIdx = idx + direction;
		if (targetIdx >= 0 && targetIdx < allConvs.length) {
			goto(RouterService.chat(allConvs[targetIdx].id));
		} else {
			conversationsStore.openNewChat();
		}
	}

	const { handleKeydown } = useKeyboardShortcuts({
		navigateToNextConversation: () => navigateToConversation(1),
		navigateToPrevConversation: () => navigateToConversation(-1)
	});

	// an installed app replaces history on link clicks too, see #lib/utils/navigation.ts
	$effect(() => {
		void deviceStore.isStandalone;
		syncLinkHistoryMode();
	});

	// Inject custom CSS at runtime through an attachment on the head style node, which reruns when
	// the setting changes; textContent keeps the value as text, never parsed as HTML
	function customCss(node: HTMLStyleElement) {
		node.textContent = (settingsStore.config.customCss as string | undefined) ?? '';
	}
</script>

<svelte:head>
	{#if settingsStore.config.customCss}
		<style {@attach customCss}></style>
	{/if}

</svelte:head>

<svelte:window onkeydown={handleKeydown} />

<Tooltip.Provider delayDuration={TOOLTIP_DELAY_DURATION}>
	{#if host}
		<Host />
	{:else if remote}
		<Remote />
	{:else}
		<Frame>{@render children?.()}</Frame>
	{/if}

	<ModeWatcher />


	{#if !remote && conversationsStore.offerOldImport}
		<ZincImportOld />
	{/if}
</Tooltip.Provider>
