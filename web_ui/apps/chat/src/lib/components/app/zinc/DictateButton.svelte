<script lang="ts">
	// The microphone button: press to record, press again to stop. The recording goes to
	// Zn (POST `url`), which answers the words; they are handed to `onText` for the box,
	// to be checked and edited. Nothing here sends a message.
	import { Mic, Square } from '@lucide/svelte';
	import { onDestroy, onMount } from 'svelte';
	import {
		NOTHING_HEARD_MSG,
		TOO_LONG_MSG,
		UNREACHABLE_MSG,
		errorText,
		micGate,
		pickRecorderType,
		statusMessage,
		type DictateStatus
	} from './dictate.ts';

	interface Props {
		/** Zn's transcribe route: /zinc/transcribe here, <base>/transcribe on /remote and host chats. */
		url: string;
		authHeaders?: Record<string, string>;
		disabled?: boolean;
		onText: (text: string) => void;
		onNote?: (note: string) => void;
	}
	let { url, authHeaders = {}, disabled = false, onText, onNote }: Props = $props();

	// two minutes, then it stops by itself: the server also caps the recording's size
	const MAX_MS = 120_000;

	let recording = $state(false);
	let busy = $state(false);
	let gateMsg = $state<string | null>(null);
	let setupMsg = $state<string | null>(null);
	let localNote = $state<string | null>(null);

	let stream: MediaStream | null = null;
	let recorder: MediaRecorder | null = null;
	let chunks: Blob[] = [];
	let timer: ReturnType<typeof setTimeout> | undefined;
	let discarded = false;

	const note = $derived(setupMsg ?? localNote);
	$effect(() => {
		onNote?.(note ?? '');
	});

	const label = $derived(
		recording
			? 'Stop recording and turn speech into text'
			: busy
				? 'Turning speech into text…'
				: (gateMsg ?? setupMsg) ?? 'Record a message. Press again to stop; the words go in the box for you to check, and nothing is sent'
	);
	const blocked = $derived(busy || !!gateMsg || !!setupMsg || disabled);

	function computeGate() {
		if (typeof window === 'undefined') return;
		gateMsg = micGate({
			protocol: window.location.protocol,
			hostname: window.location.hostname,
			secureContext: window.isSecureContext,
			hasRecorder: typeof MediaRecorder !== 'undefined' && !!navigator.mediaDevices?.getUserMedia
		});
	}

	async function probe() {
		try {
			const r = await fetch(url, { headers: authHeaders, credentials: 'same-origin' });
			if (r.status === 404) {
				setupMsg = 'Speech to text needs a newer Zinc on this computer.';
				return;
			}
			if (!r.ok) return; // the recording itself will say what is wrong
			const b = (await r.json().catch(() => null)) as DictateStatus | null;
			if (b) setupMsg = statusMessage(b);
		} catch {
			// no answer yet; the button still tries, and says so then
		}
	}

	function stopTracks() {
		stream?.getTracks().forEach((t) => t.stop());
		stream = null;
	}

	function stop(sendIt: boolean) {
		discarded = !sendIt;
		clearTimeout(timer);
		if (recorder?.state === 'recording') recorder.stop();
		else stopTracks();
	}

	async function send(blob: Blob) {
		busy = true;
		try {
			const r = await fetch(url, {
				method: 'POST',
				headers: { ...authHeaders, ...(blob.type ? { 'Content-Type': blob.type } : {}) },
				credentials: 'same-origin',
				body: blob
			});
			const b = (await r.json().catch(() => null)) as (DictateStatus & { text?: unknown; error?: unknown }) | null;
			if (!r.ok) {
				localNote = errorText(b, r.status === 413 ? TOO_LONG_MSG : 'Speech to text failed.');
				if (r.status === 503 && b) setupMsg = statusMessage({ available: false, missing: b.missing, message: b.message }) ?? setupMsg;
				return;
			}
			const text = typeof b?.text === 'string' ? b.text.trim() : '';
			if (!text) {
				localNote = NOTHING_HEARD_MSG;
				return;
			}
			onText(text);
		} catch {
			localNote = UNREACHABLE_MSG;
		} finally {
			busy = false;
		}
	}

	async function toggle() {
		if (recording) return stop(true);
		if (blocked) return;
		localNote = null;
		try {
			stream = await navigator.mediaDevices.getUserMedia({ audio: true });
		} catch (e) {
			const name = e instanceof DOMException ? e.name : '';
			localNote =
				name === 'NotAllowedError'
					? 'The browser refused the microphone. Allow it for this page, then try again.'
					: name === 'NotFoundError'
						? 'No microphone was found on this device.'
						: 'Could not start recording.';
			return;
		}
		const mime = pickRecorderType((t) => {
			try {
				return MediaRecorder.isTypeSupported(t);
			} catch {
				return false;
			}
		});
		chunks = [];
		discarded = false;
		recorder = new MediaRecorder(stream, mime ? { mimeType: mime } : undefined);
		recorder.ondataavailable = (e) => {
			if (e.data.size > 0) chunks.push(e.data);
		};
		recorder.onstop = () => {
			recording = false;
			clearTimeout(timer);
			stopTracks();
			const blob = new Blob(chunks, { type: recorder?.mimeType || '' });
			chunks = [];
			recorder = null;
			if (!discarded && blob.size > 0) void send(blob);
			else if (!discarded) localNote = NOTHING_HEARD_MSG;
		};
		recorder.start();
		recording = true;
		timer = setTimeout(() => stop(true), MAX_MS);
	}

	onMount(() => {
		computeGate();
		void probe();
	});
	onDestroy(() => {
		discarded = true;
		clearTimeout(timer);
		if (recorder?.state === 'recording') recorder.stop();
		stopTracks();
	});
</script>

<button
	type="button"
	class="dictate-btn"
	data-recording={recording}
	disabled={blocked}
	aria-label={label}
	title={label}
	onclick={() => void toggle()}
>
	{#if recording}<Square size={16} />{:else}<Mic size={18} />{/if}
</button>

<style>
	.dictate-btn {
		display: grid;
		place-items: center;
		flex: none;
		width: 40px;
		height: 40px;
		min-width: 40px;
		padding: 0;
		border: 0;
		border-radius: 50%;
		background: transparent;
		color: inherit;
		cursor: pointer;
		touch-action: manipulation;
	}
	.dictate-btn:disabled {
		opacity: 0.45;
		cursor: default;
	}
	.dictate-btn[data-recording='true'] {
		color: #c0392b;
	}
</style>
