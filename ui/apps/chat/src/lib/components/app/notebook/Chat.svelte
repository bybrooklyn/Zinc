<script lang="ts">
	// The sheet of one chat: the conversation scrolls, the field stays at the bottom.
	import { ArrowDown } from '@lucide/svelte';
	import {
		ChatScreenDragOverlay,
		ChatScreenServerError,
		DialogConversationDelete,
		ServerLoadingSplash
	} from '#lib/components/app/index.ts';
	import { MessageRole } from '#lib/enums/index.ts';
	import { useChatScreenDragAndDrop } from '#lib/hooks/use-chat-screen-drag-and-drop.svelte.ts';
	import { useChatScreenFileUpload } from '#lib/hooks/use-chat-screen-file-upload.svelte.ts';
	import { useKeyboardShortcuts } from '#lib/hooks/use-keyboard-shortcuts.svelte.ts';
	import { createStickToBottom } from '#lib/hooks/use-stick-to-bottom.svelte.ts';
	import { chatStore, conversationsStore, serverStore, settingsStore } from '#lib/stores/index.ts';
	import type { ChatUploadedFile } from '#lib/types/index.ts';
	import { copyToClipboard } from '#lib/utils/index.ts';
	import { page } from '$app/state';
	import { tick, untrack } from 'svelte';
	import { Copy } from '@lucide/svelte';
	import Composer from './Composer.svelte';
	import { EASE, rise, still } from './motion.ts';
	import Reply from './Reply.svelte';
	import UserBubble from './UserBubble.svelte';

	const stick = createStickToBottom();
	let scroller: HTMLDivElement | undefined = $state();
	let column: HTMLDivElement | undefined = $state();
	let pin: HTMLDivElement | undefined = $state();
	let foot: HTMLDivElement | undefined = $state();
	const upload = useChatScreenFileUpload();
	const drag = useChatScreenDragAndDrop({ onDrop: upload.handleFileUpload });

	const messages = $derived(conversationsStore.activeMessages.filter((m) => m.role !== MessageRole.SYSTEM));
	const lastReply = $derived(messages.findLastIndex((m) => m.role === MessageRole.ASSISTANT));
	const empty = $derived(!page.params.id && !messages.length && !chatStore.isLoading);

	// with the first message the field moves from the middle down to its place (300 ms, as the message rises), and
	// the line above it fades upward where it stood
	const field = () => foot?.querySelector<HTMLElement>('.nb-composer');
	let wasEmpty = false;
	let from: number | undefined;
	let hello: { node: HTMLElement; box: DOMRect } | undefined;
	$effect.pre(() => {
		if (!empty && wasEmpty) {
			from = field()?.getBoundingClientRect().top;
			const h = foot?.querySelector<HTMLElement>('.nb-hello');
			hello = h ? { node: h.cloneNode(true) as HTMLElement, box: h.getBoundingClientRect() } : undefined;
		}
		wasEmpty = empty;
	});
	$effect(() => {
		if (empty || from === undefined) return;
		const el = field();
		const by = from - (el?.getBoundingClientRect().top ?? from);
		from = undefined;
		if (still()) return;
		if (el && by) el.animate([{ transform: `translateY(${by}px)` }, { transform: 'none' }], { duration: 300, easing: EASE });
		if (!hello) return;
		const { node, box } = hello;
		hello = undefined;
		node.setAttribute('aria-hidden', 'true');
		Object.assign(node.style, { position: 'fixed', left: `${box.x}px`, top: `${box.y}px`, width: `${box.width}px`, margin: '0', pointerEvents: 'none' });
		foot?.append(node);
		node.animate([{ opacity: 1 }, { opacity: 0, transform: 'translateY(-10px)' }], { duration: 200, easing: EASE, fill: 'forwards' }).onfinish = () => node.remove();
	});

	let deleting = $state(false);
	const { handleKeydown } = useKeyboardShortcuts({
		deleteActiveConversation: () => (deleting = !!conversationsStore.activeConversation)
	});
	async function remove() {
		const c = conversationsStore.activeConversation;
		if (c) await conversationsStore.deleteConversation(c.id);
		deleting = false;
	}

	async function send(message: string, files: ChatUploadedFile[]) {
		stick.glideToBottom();
		await chatStore.sendMessage(message, $state.snapshot(files));
		return true;
	}

	$effect(() => {
		if (!scroller) return;
		const el = scroller;
		const sizes = new ResizeObserver(() => el.parentElement?.style.setProperty('--nb-gutter', `${el.offsetWidth - el.clientWidth}px`));
		sizes.observe(el);
		return () => sizes.disconnect();
	});
	$effect(() => {
		stick.setEnabled(!settingsStore.config.disableAutoScroll);
	});
	$effect(() => {
		if (!scroller || !column) return;
		stick.attach(scroller, column, pin);
		// the file sheet holds a line while it moves
		const box = scroller;
		const hold = () => stick.release();
		box.addEventListener('nbhold', hold);
		return () => {
			box.removeEventListener('nbhold', hold);
			stick.detach();
		};
	});
	// another chat opens at its end
	let shown = '';
	$effect(() => {
		const id = conversationsStore.activeConversation?.id ?? '';
		if (!id || id === shown || !messages.length) return;
		shown = id;
		column?.style.removeProperty('padding-bottom');
		untrack(() => void tick().then(() => stick.scrollToBottom()));
	});
</script>

<svelte:window onkeydown={handleKeydown} />

{#if drag.isDragOver}<ChatScreenDragOverlay />{/if}

{#if serverStore.loading}
	<ServerLoadingSplash />
{:else}
	<div
		class={['nb-chat chat-messages', empty && 'nb-start']}
		ondragenter={drag.dragHandlers.dragenter}
		ondragleave={drag.dragHandlers.dragleave}
		ondragover={drag.dragHandlers.dragover}
		ondrop={drag.dragHandlers.drop}
		role="main"
	>
		<div bind:this={scroller} class="nb-scroll" onscroll={() => stick.handleScroll()}>
			<div bind:this={column} class="nb-column">
				{#if conversationsStore.mode === 'local'}
					<p class="nb-hint nb-turn">These chats are kept only in this browser.</p>
				{/if}
				{#key conversationsStore.activeConversation?.id ?? 'new'}
					{#each messages as m, i (m.id)}
						{#if m.role === MessageRole.USER}
							<div class="chat-message-user nb-turn" {@attach Date.now() - m.timestamp < 1500 && rise}>
								<UserBubble attachments={m.extra} content={m.content} />
								<div class="nb-actions">
									<button aria-label="Copy" onclick={() => void copyToClipboard(m.content, 'Message copied to clipboard')} title="Copy" type="button"><Copy size={15} strokeWidth={1.7} /></button>
								</div>
							</div>
						{:else}
							<Reply isLast={i === lastReply} isStreaming={chatStore.isLoading && i === messages.length - 1} message={m} />
						{/if}
					{/each}
				{/key}
				<div bind:this={pin} aria-hidden="true" class="stick-to-bottom-pin"></div>
			</div>
		</div>

		<div bind:this={foot} class="nb-foot">
			{#if stick.farFromBottom}
				<button aria-label="Scroll to bottom" class="nb-down" onclick={() => stick.scrollToBottom('smooth')} type="button"><ArrowDown size={16} /></button>
			{/if}
			{#if empty}<h1 class="nb-hello">What are we making today?</h1>{/if}
			<ChatScreenServerError />
			<Composer
				bind:uploadedFiles={upload.uploadedFiles}
				disabled={!!serverStore.error}
				start={empty}
				onFileRemove={upload.handleFileRemove}
				onFilesAdd={upload.handleFileUpload}
				onSend={send}
			/>
		</div>
	</div>
{/if}

<DialogConversationDelete bind:open={deleting} onCancel={() => (deleting = false)} onConfirm={remove} />
