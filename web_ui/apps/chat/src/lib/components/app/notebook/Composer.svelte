<script lang="ts">
	// The one wide field. While a turn runs, what is sent waits its turn (held.ts).
	import { Square, X } from '@lucide/svelte';
	import { ChatAttachmentsList, ChatFormActionsAdd, ChatFormInputFileInputInvisible, ZincContextGauge } from '#lib/components/app/index.ts';
	import { offered, takePrompt } from '#lib/components/app/zinc/rich/rich-prompt.svelte.ts';
	import { placeOffered } from '#lib/components/app/zinc/rich/place-offered.ts';
	import { OPEN_OVERLAY_SELECTOR, SETTING_CONFIG_DEFAULT } from '#lib/constants/index.ts';
	import { setChatFormActionsContext } from '#lib/contexts/index.ts';
	import { KeyboardKey, MimeTypeText } from '#lib/enums/index.ts';
	import { useDraftMessages } from '#lib/hooks/use-draft-messages.svelte.ts';
	import { chatStore, conversationsStore, deviceStore, serverStore, settingsStore, uiStore } from '#lib/stores/index.ts';
	import type { ChatUploadedFile } from '#lib/types/index.ts';
	import DictateButton from '#lib/components/app/zinc/DictateButton.svelte';
	import { appendDictated } from '#lib/components/app/zinc/dictate.ts';
	import { getAuthHeaders, hapticTap, isIMEComposing, shouldTypeToFocus } from '#lib/utils/index.ts';
	import { serverUrl } from '#lib/utils/server-config.ts';
	import { tick, untrack } from 'svelte';
	import Icon from './Icon.svelte';
	import NoticeLine from './NoticeLine.svelte';
	import Options from './Options.svelte';
	import { decide, seen } from './held.ts';
	import { held } from './held.svelte.ts';
	import { EASE, still } from './motion.ts';

	interface Props {
		uploadedFiles?: ChatUploadedFile[];
		disabled?: boolean;
		start?: boolean;
		onFilesAdd: (files: File[]) => void;
		onFileRemove: (id: string) => void;
		onSend: (message: string, files: ChatUploadedFile[]) => Promise<boolean>;
	}
	let { uploadedFiles = $bindable([]), disabled = false, start = false, onFilesAdd, onFileRemove, onSend }: Props = $props();

	let message = $state('');
	let dictateNote = $state('');
	let box: HTMLTextAreaElement | undefined = $state();
	let fileInput: ChatFormInputFileInputInvisible | undefined = $state();
	let folderInput: ChatFormInputFileInputInvisible | undefined = $state();

	const conv = $derived(conversationsStore.activeConversation?.id);
	const loading = $derived(chatStore.isLoading);
	const waiting = $derived(conv ? held.of(conv) : []);
	const has = $derived(message.trim().length > 0 || uploadedFiles.length > 0);
	const reading = $derived(uploadedFiles.some((f) => f.isLoading));
	const stopping = $derived(loading && !has);

	// only while it thinks or looks things up is there something to cut short
	const canAnswerNow = $derived.by(() => {
		const a = loading ? chatStore.activity : undefined;
		const last = conversationsStore.activeMessages.at(-1);
		if (!a || !last || last.content) return false;
		return a.doing === 'thinking' || !!last.tools?.some((t) => t.ok === undefined && /search|fetch/.test(t.name));
	});

	// the context ring only once the window is more than half full
	const full = $derived.by(() => {
		const t = conversationsStore.activeMessages.findLast((m) => m.timings)?.timings;
		const used = (t?.cache_n ?? 0) + (t?.prompt_n ?? 0) + (t?.predicted_n ?? 0);
		return !!serverStore.nCtx && used / serverStore.nCtx > 0.5;
	});

	const { clearDraft } = useDraftMessages({
		getChatId: () => conv,
		getFiles: () => uploadedFiles,
		getMessage: () => message,
		setFiles: (f) => (uploadedFiles = f),
		setMessage: (m) => (message = m)
	});

	const files = new Map<string, ChatUploadedFile[]>();

	async function send(text: string, attached: ChatUploadedFile[]) {
		if (await onSend(text, attached)) return;
		message = [text, message].filter(Boolean).join('\n\n');
		uploadedFiles = [...attached, ...uploadedFiles];
	}

	function submit() {
		if (!has || disabled || reading) return;
		hapticTap();
		const text = message.trim();
		const attached = [...uploadedFiles];
		message = '';
		uploadedFiles = [];
		clearDraft();
		if (loading && conv) {
			held.add(conv, text);
			files.set(held.of(conv).at(-1)!.id, attached);
		} else void send(text, attached);
	}

	function takeBack(id: string) {
		if (!conv) return;
		const h = held.of(conv).find((x) => x.id === id);
		if (!h) return;
		held.drop(conv, id);
		message = [message, h.text].filter(Boolean).join('\n\n');
		uploadedFiles = [...uploadedFiles, ...(files.get(id) ?? [])];
		void tick().then(() => box?.focus());
	}

	// held messages leave when their chat's turn is over; a moment is left for a reply to reattach
	$effect(() => {
		const id = conv;
		const running = loading;
		if (!id || !held.of(id).length) return;
		if (running) return untrack(() => held.set(id, seen(held.of(id))));
		const timer = setTimeout(() => {
			const last = conversationsStore.activeMessages.at(-1);
			const bad = last?.role === 'assistant' && (!!last.error || !!last.timings?.stopped);
			const step = decide(held.of(id), chatStore.isLoading ? 'running' : bad ? 'bad' : 'ok');
			if (step.do === 'wait') return;
			if (step.do === 'back') {
				const back = held.of(id).flatMap((h) => files.get(h.id) ?? []);
				held.set(id, []);
				message = [step.text, message].filter(Boolean).join('\n\n');
				uploadedFiles = [...back, ...uploadedFiles];
				return;
			}
			held.set(id, step.rest);
			void send(step.next.text, files.get(step.next.id) ?? []);
		}, 600);
		return () => clearTimeout(timer);
	});

	// the field grows and shrinks smoothly, its bottom edge still and the last line in sight
	let height = 0;
	let growing: Animation | undefined;
	$effect(() => {
		void message;
		if (!box) return;
		const el = box;
		const from = growing?.playState === 'running' ? el.offsetHeight : height;
		growing?.cancel();
		const to = (height = el.offsetHeight);
		el.style.overflow = '';
		if (!from || from === to || still()) return;
		const scrolls = el.scrollHeight > el.clientHeight;
		if (!scrolls) el.style.overflow = 'hidden';
		const anim = (growing = el.animate([{ height: `${from}px`, minHeight: 0 }, { height: `${to}px`, minHeight: 0 }], { duration: 170, easing: EASE }));
		const follow = () => {
			if (anim !== growing || anim.playState !== 'running') return;
			el.scrollTop = el.scrollHeight;
			requestAnimationFrame(follow);
		};
		follow();
		anim.onfinish = () => {
			el.style.overflow = '';
			if (!scrolls) el.scrollTop = 0;
		};
	});

	const config = $derived(settingsStore.config);
	const pasteAt = $derived.by(() => {
		const n = Number(config.pasteLongTextToFileLen);
		return Number.isNaN(n) ? Number(SETTING_CONFIG_DEFAULT.pasteLongTextToFileLen) : n;
	});
	let pasted = false;
	function onpaste(e: ClipboardEvent) {
		pasted = true;
		setTimeout(() => (pasted = false), 300);
		if (!e.clipboardData) return;
		const got = Array.from(e.clipboardData.items)
			.filter((i) => i.kind === 'file')
			.map((i) => i.getAsFile())
			.filter((f): f is File => f !== null);
		if (got.length) return (e.preventDefault(), add(got));
		const text = e.clipboardData.getData(MimeTypeText.PLAIN);
		if (text.length && pasteAt > 0 && text.length > pasteAt) {
			e.preventDefault();
			add([new File([text], 'Pasted', { type: MimeTypeText.PLAIN })]);
		}
	}

	function add(got: File[]) {
		onFilesAdd(got);
		// read-ahead: once uploaded, zn pre-reads the attachment
		void chatStore
			.attachReadAhead(got.map((file) => ({ file, id: '', name: file.name, size: file.size, type: file.type }) as ChatUploadedFile), message)
			.catch(() => {});
	}

	// read ahead while typing: after a pause, or at once on a paste
	$effect(() => {
		const text = message;
		const p = pasted;
		pasted = false;
		chatStore.readAhead(text, p);
	});

	function onkeydown(e: KeyboardEvent) {
		if (e.key !== KeyboardKey.ENTER || e.shiftKey || isIMEComposing(e)) return;
		const sendOnEnter = config.sendOnEnter !== false && !deviceStore.isTouch;
		if ((e.ctrlKey || e.metaKey) === sendOnEnter) return;
		e.preventDefault();
		submit();
	}

	function onwindowkey(e: KeyboardEvent) {
		if (e.key === KeyboardKey.ESCAPE) {
			if (e.defaultPrevented || !loading || isIMEComposing(e) || document.querySelector(OPEN_OVERLAY_SELECTOR)) return;
			e.preventDefault();
			chatStore.stopGeneration();
		} else if (!disabled && !deviceStore.isMobile && shouldTypeToFocus(e)) box?.focus();
	}

	$effect(() => {
		void conv;
		if (!deviceStore.isTouch) untrack(() => box?.focus({ preventScroll: true }));
	});

	$effect(() => {
		if (!uiStore.composerFocusRequested) return;
		uiStore.composerFocusRequested = false;
		setTimeout(() => box?.focus(), 0);
	});

	// a rich answer's button puts its prompt in the box, not sent
	let put = ''; // the line a button last put there
	$effect(() => {
		if (!offered.text) return;
		const t = takePrompt();
		message = placeOffered(untrack(() => message), put, t);
		put = t;
		void tick().then(() => box?.focus());
	});

	setChatFormActionsContext({
		get disabled() {
			return disabled;
		},
		get onFilesSelect() {
			return add;
		},
		get onFileUpload() {
			return () => fileInput?.click();
		},
		get onFolderUpload() {
			return () => folderInput?.click();
		}
	});
</script>

<svelte:window onkeydown={onwindowkey} />

<ChatFormInputFileInputInvisible bind:this={fileInput} onFileSelect={add} />
<ChatFormInputFileInputInvisible bind:this={folderInput} directory onFileSelect={add} />

{#if waiting.length}
	<div class="nb-held">
		{#each waiting as h (h.id)}
			<div class="nb-mine nb-dimmed">
				<div class="nb-bubble">{h.text || 'Files'}</div>
				<div class="nb-hint">
					Sends when this is done
					<button onclick={() => takeBack(h.id)} type="button">take back <X aria-hidden="true" size={13} /></button>
				</div>
			</div>
		{/each}
	</div>
{/if}

<form class="nb-composer" onsubmit={(e) => (e.preventDefault(), submit())}>
	<div class="nb-aside">
		{#if dictateNote}<span role="status">{dictateNote}</span>{/if}
		<NoticeLine />
		{#if canAnswerNow}<button onclick={() => chatStore.answerNow()} type="button">Answer now</button>{/if}
	</div>
	<div class="nb-field">
		{#if uploadedFiles.length}
			<ChatAttachmentsList bind:uploadedFiles class="nb-files" limitToSingleRow {onFileRemove} />
		{/if}
		<div class="nb-line">
			<div class="nb-add"><ChatFormActionsAdd /></div>
			<Options {disabled} {start} />
			<textarea
				aria-label="Message"
				bind:this={box}
				bind:value={message}
				{disabled}
				{onkeydown}
				{onpaste}
				placeholder={!loading && start ? 'Ask Zinc' : deviceStore.isMobile ? 'Write a message' : 'Write your next message'}
				rows="1"
			></textarea>
			<DictateButton
				url={serverUrl('/zinc/transcribe')}
				authHeaders={getAuthHeaders()}
				{disabled}
				onText={(t) => {
					message = appendDictated(message, t);
					void tick().then(() => box?.focus());
				}}
				onNote={(n) => (dictateNote = n)}
			/>
			{#if full}<div class="nb-tools"><ZincContextGauge /></div>{/if}
			{#if loading && has}
				<button aria-label="Stop" class="nb-btn" onclick={() => chatStore.stopGeneration()} title="Stop (Esc)" type="button"><Icon name="stop" /></button>
			{/if}
			<!-- one button: send, which turns into stop while there is nothing to send -->
			<button
				aria-label={stopping ? 'Stop' : loading ? 'Send when done' : 'Send'}
				class={['nb-go', stopping && 'nb-stopping']}
				disabled={!stopping && (!has || disabled || reading)}
				onclick={(e) => stopping && (e.preventDefault(), chatStore.stopGeneration())}
				title={stopping ? 'Stop (Esc)' : 'Send'}
				type={stopping ? 'button' : 'submit'}
			><Icon name="send" /><Icon name="stop" /></button>
		</div>
	</div>
</form>
