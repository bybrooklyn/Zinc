<script lang="ts">
	// One chat in the list: plain text, a bubble with its menu under the mouse or the keyboard.
	// A finger holds it down for the menu.
	import { Ellipsis } from '@lucide/svelte';
	import DropdownMenuActions from '../navigation/DropdownMenuActions.svelte';
	import ConversationActions from '../navigation/ConversationActions.svelte';
	import { focusField } from './field.ts';
	import { deviceStore } from '#lib/stores/index.ts';
	import { RouterService } from '#lib/services/router.service.ts';
	import type { DatabaseConversation } from '#lib/types/index.ts';

	interface Props {
		chat: DatabaseConversation;
		active: boolean;
		running: boolean;
		onPick: () => void;
	}
	let { active, chat, onPick, running }: Props = $props();

	const HOLD_MS = 500;
	let open = $state(false);
	let held = false;
	let touch = false;
	let timer: ReturnType<typeof setTimeout> | undefined;
	const release = () => clearTimeout(timer);
	function press(e: PointerEvent) {
		held = false;
		touch = e.pointerType === 'touch';
		if (touch) timer = setTimeout(() => (held = open = true), HOLD_MS);
	}
	function click(e: MouseEvent) {
		// the hold opened the menu: it is not also a pick
		if (held) e.preventDefault();
		else {
			// picking a chat never opens a phone's keyboard
			if (!deviceStore.isTouch) focusField();
			onPick();
		}
		held = false;
	}
</script>

<li class={[active && 'nb-on', open && 'nb-open']}>
	<a
		aria-current={active ? 'page' : undefined}
		data-sveltekit-reset="false"
		href={RouterService.chat(chat.id)}
		onclick={click}
		oncontextmenu={(e) => touch && e.preventDefault()}
		onpointercancel={release}
		onpointerdown={press}
		onpointerleave={release}
		onpointerup={release}
		title={chat.name || 'New chat'}>{chat.name || 'New chat'}</a
	>
	{#if running && !active}<span class="nb-dot" title="Working"></span>{/if}
	<ConversationActions conversation={chat} isActive={active}>
		{#snippet children(actions)}
			{#if actions.length}
				<DropdownMenuActions {actions} bind:open triggerClass="nb-more" triggerIcon={Ellipsis} triggerTooltip="Rename, delete and export" />
			{/if}
		{/snippet}
	</ConversationActions>
</li>
