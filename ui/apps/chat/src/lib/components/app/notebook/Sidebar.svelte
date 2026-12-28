<script lang="ts">
	// Flat on the darkest ground: the name, the three ways in, the chats, Settings last.
	// Folded, the same icons stand in the same places.
	import { MoreHorizontal, PanelLeftClose } from '@lucide/svelte';
	import {
		DialogConversationDelete,
		DialogConversationRename,
		DialogSearch,
		DialogSettingsChat
	} from '#lib/components/app/index.ts';
	import DropdownMenuActions from '../navigation/DropdownMenuActions.svelte';
	import ConversationActions from '../navigation/ConversationActions.svelte';
	import { panel } from '../zinc/panel/panel.svelte.ts';
	import { SidebarAction } from '#lib/enums/index.ts';
	import { useKeyboardShortcuts } from '#lib/hooks/use-keyboard-shortcuts.svelte.ts';
	import { RouterService } from '#lib/services/router.service.ts';
	import { chatStore, conversationsStore, deviceStore, uiStore } from '#lib/stores/index.ts';
	import { goto } from '#lib/utils/navigation.ts';
	import { resolve } from '$app/paths';
	import { ROUTES } from '#lib/constants/index.ts';
	import { page } from '$app/state';
	import { untrack } from 'svelte';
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
		void conversationsStore.openNewChat();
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
	const running = $derived(new Set(chatStore.getAllLoadingChats()));
</script>

<svelte:window onkeydown={handleKeydown} />

{#if deviceStore.isMobile && open}
	<button aria-label="Close navigation" class="nb-shade" onclick={() => (uiStore.isSidebarExpanded = false)} type="button"></button>
{/if}

<aside aria-label="Navigation" class={['nb-sidebar', !open && 'nb-rail']} inert={deviceStore.isMobile && !open}>
	<div class="nb-brand">
		<button aria-label={open ? 'Zinc, start page' : 'Open sidebar'} class="nb-nav nb-z" onclick={() => (open ? newChat() : (uiStore.isSidebarExpanded = true))} title={open ? 'Zinc' : 'Open sidebar'} type="button">
			<Icon name="zinc" size={22} /><span>Zinc</span>
		</button>
		{#if open}
			<button aria-label="Close sidebar" class="nb-fold" onclick={() => (uiStore.isSidebarExpanded = false)} title="Close sidebar" type="button"><PanelLeftClose size={17} strokeWidth={1.7} /></button>
		{/if}
	</div>
	<nav>
		<button aria-label="New chat" class="nb-nav" onclick={newChat} title="New chat" type="button"><Icon name="new" /><span>New chat</span></button>
		<button aria-label="Search" class="nb-nav" onclick={() => (leave(), (searchOpen = true))} title="Search" type="button"><Icon name="search" /><span>Search</span></button>
		<button aria-label="Files" class="nb-nav" onclick={files} title="Files" type="button"><Icon name="files" /><span>Files</span></button>
	</nav>
	{#if open}
		<ul class="nb-chats">
			{#each conversationsStore.conversations as c (c.id)}
				<li class={[page.params.id === c.id && 'nb-on']}>
					<a aria-current={page.params.id === c.id ? 'page' : undefined} href={RouterService.chat(c.id)} onclick={leave} title={c.name || 'New chat'}>{c.name || 'New chat'}</a>
					{#if running.has(c.id) && page.params.id !== c.id}<span class="nb-dot" title="Working"></span>{/if}
					<ConversationActions conversation={c} isActive={page.params.id === c.id}>
						{#snippet children(actions)}
							{#if actions.length}
								<DropdownMenuActions {actions} triggerClass="nb-more" triggerIcon={MoreHorizontal} triggerTooltip="More" />
							{/if}
						{/snippet}
					</ConversationActions>
				</li>
			{/each}
		</ul>
	{/if}
	<button aria-label="Settings" class="nb-nav nb-settings" onclick={settings} title="Settings" type="button"><Icon name="settings" /><span>Settings</span></button>
</aside>

<DialogConversationRename bind:value={draft} currentTitle={renameTarget?.name ?? ''} onCancel={() => (uiStore.conversationRenameId = null)} onConfirm={rename} open={!!renameTarget} />
<DialogConversationDelete onCancel={() => (uiStore.conversationDeleteId = null)} onConfirm={remove} open={!!deleteTarget} />
<DialogSettingsChat bind:open={settingsOpen} />
<DialogSearch bind:open={searchOpen} onAction={act} />
