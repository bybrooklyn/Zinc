<script lang="ts">
	// Flat on the darkest ground: the name, the three ways in, the chats, Settings last.
	// Folded, the same icons stand in the same places.
	import {
		DialogConversationDelete,
		DialogConversationRename,
		DialogSearch,
		DialogSettingsChat
	} from '#lib/components/app/index.ts';
	import { panel } from '../zinc/panel/panel.svelte.ts';
	import { SidebarAction } from '#lib/enums/index.ts';
	import { useKeyboardShortcuts } from '#lib/hooks/use-keyboard-shortcuts.svelte.ts';
	import { chatStore, conversationsStore, deviceStore, uiStore } from '#lib/stores/index.ts';
	import { goto } from '#lib/utils/navigation.ts';
	import { resolve } from '$app/paths';
	import { ROUTES } from '#lib/constants/index.ts';
	import { page } from '$app/state';
	import { untrack } from 'svelte';
	import ChatRow from './ChatRow.svelte';
	import { startChat } from './field.ts';
	import Icon from './Icon.svelte';

	let searchOpen = $state(false);
	let settingsOpen = $state(false);
	const open = $derived(uiStore.isSidebarExpanded);

	// on a phone the list lies over the chat and leaves when something is picked
	const leave = () => {
		if (deviceStore.isMobile) uiStore.isSidebarExpanded = false;
	};
	function newChat() {
		leave();
		startChat();
	}
	function files() {
		leave();
		const chat = conversationsStore.activeConversation?.id ?? '';
		if (panel.chat === chat && panel.chat !== null) panel.close();
		else panel.open(chat, '');
	}
	function settings() {
		leave();
		if (deviceStore.isMobile) void goto(resolve(ROUTES.SETTINGS));
		else settingsOpen = true;
	}
	function act(a: SidebarAction) {
		if (a === SidebarAction.NEW_CHAT) newChat();
		else if (a === SidebarAction.SETTINGS) settings();
		else searchOpen = true;
	}

	const { handleKeydown } = useKeyboardShortcuts({
		openSearch: () => (searchOpen = true),
		openSettings: settings,
		toggleSidebar: () => (uiStore.isSidebarExpanded = !uiStore.isSidebarExpanded),
		editActiveConversation: () => {
			const id = conversationsStore.activeConversation?.id;
			if (id) uiStore.openConversationRename(id);
		}
	});

	// rename and delete dialogs
	const renameTarget = $derived(conversationsStore.conversations.find((c) => c.id === uiStore.conversationRenameId));
	const deleteTarget = $derived(conversationsStore.conversations.find((c) => c.id === uiStore.conversationDeleteId));
	let draft = $state('');
	$effect.pre(() => {
		if (uiStore.conversationRenameId) untrack(() => (draft = renameTarget?.name ?? ''));
	});
	async function rename() {
		const id = renameTarget?.id;
		const name = draft.trim();
		if (!id || !name) return;
		await conversationsStore.updateConversationName(id, name);
		uiStore.conversationRenameId = null;
	}
	async function remove() {
		const id = uiStore.conversationDeleteId;
		uiStore.conversationDeleteId = null;
		if (id) await conversationsStore.deleteConversation(id);
	}
	// the phone's list closes by a tap beside it, a swipe to the left, or back
	function close() {
		if ((page.state as { nbList?: boolean }).nbList) history.back();
		uiStore.isSidebarExpanded = false;
	}
	let at: { x: number; y: number } | undefined;
	const ontouchstart = (e: TouchEvent) => (at = { x: e.touches[0].clientX, y: e.touches[0].clientY });
	function ontouchend(e: TouchEvent) {
		const t = e.changedTouches[0];
		if (deviceStore.isMobile && at && at.x - t.clientX > 60 && Math.abs(at.y - t.clientY) < at.x - t.clientX) close();
		at = undefined;
	}
	const running = $derived(new Set(chatStore.getAllLoadingChats()));
</script>

<svelte:window onkeydown={handleKeydown} />

{#if deviceStore.isMobile && open}
	<button aria-label="Close navigation" class="nb-shade" onclick={close} {ontouchend} {ontouchstart} type="button"></button>
{/if}

<aside aria-label="Navigation" class={['nb-sidebar', !open && 'nb-rail']} inert={deviceStore.isMobile && !open} {ontouchend} {ontouchstart}>
	<div class="nb-brand">
		<button aria-label={open ? 'Zinc, start page' : 'Open sidebar'} class="nb-nav nb-z" onclick={() => (open ? newChat() : (uiStore.isSidebarExpanded = true))} title={open ? 'Zinc' : 'Open sidebar'} type="button">
			<Icon name="zinc" size={22} /><span>Zinc</span>
		</button>
		{#if open}
			<button aria-label="Close sidebar" class="nb-fold" onclick={() => (uiStore.isSidebarExpanded = false)} title="Close sidebar" type="button"><Icon name="panel" size={19} /></button>
		{/if}
	</div>
	<nav>
		<button aria-label="New chat" class="nb-nav" onclick={newChat} title="New chat" type="button"><Icon name="new" /><span>New chat</span></button>
		<button aria-label="Search" class="nb-nav" onclick={() => (leave(), (searchOpen = true))} title="Search" type="button"><Icon name="search" /><span>Search</span></button>
		<button aria-label="Files" class="nb-nav" onclick={files} title="Files" type="button"><Icon name="files" /><span>Files</span></button>
	</nav>
		<ul class="nb-chats" inert={!open}>
			{#each conversationsStore.conversations as c (c.id)}
				<ChatRow active={page.params.id === c.id} chat={c} onPick={leave} running={running.has(c.id)} />
			{/each}
		</ul>
	<button aria-label="Settings" class="nb-nav nb-settings" onclick={settings} title="Settings" type="button"><Icon name="settings" /><span>Settings</span></button>
</aside>

<DialogConversationRename bind:value={draft} currentTitle={renameTarget?.name ?? ''} onCancel={() => (uiStore.conversationRenameId = null)} onConfirm={rename} open={!!renameTarget} />
<DialogConversationDelete onCancel={() => (uiStore.conversationDeleteId = null)} onConfirm={remove} open={!!deleteTarget} />
<DialogSettingsChat bind:open={settingsOpen} />
<DialogSearch bind:open={searchOpen} onAction={act} />
