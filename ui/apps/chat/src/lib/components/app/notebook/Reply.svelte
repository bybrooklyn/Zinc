<script lang="ts">
	// A reply in the order it happened: each step's two lines in the margin, beside what was
	// said and the card of what was done.
	import { SvelteMap } from 'svelte/reactivity';
	import { Copy, RefreshCw } from '@lucide/svelte';
	import { ChatMessageActionCardPermissionRequest, ChatMessageSources } from '#lib/components/app/index.ts';
	import RichContent from '../zinc/rich/RichContent.svelte';
	import FileList from '../zinc/steps/FileList.svelte';
	import Notice from '../zinc/steps/Notice.svelte';
	import { words } from '../zinc/steps/activity.ts';
	import { cited, MARK, mark } from '../zinc/steps/cites.ts';
	import { now } from '../zinc/steps/clock.ts';
	import { stripNote } from '../zinc/steps/cut.ts';
	import { arg, duration, foldLine, kindOf, stateOf } from '../zinc/steps/labels.ts';
	import { webLine } from '../zinc/steps/web.ts';
	import { panel } from '../zinc/panel/panel.svelte.ts';
	import { STATS_UNITS } from '#lib/constants/index.ts';
	import { chatStore, conversationsStore, settingsStore } from '#lib/stores/index.ts';
	import type { DatabaseMessage, ToolStep } from '#lib/types/index.ts';
	import { copyToClipboard } from '#lib/utils/index.ts';
	import Card from './Card.svelte';
	import { words as softly } from './motion.ts';
	import { entries, isWeb, note } from './entries.ts';
	import { thoughtFor, thinkingSince } from './thought.ts';

	let { message, isStreaming = false, isLast = false }: { message: DatabaseMessage; isStreaming?: boolean; isLast?: boolean } = $props();

	/** steps from which a finished turn folds into one line */
	const FOLD_FROM = 6;

	const steps = $derived(message.tools ?? []);
	const stripped = $derived(stripNote(message.content, message.parts));
	const all = $derived(entries(stripped.content, stripped.parts, steps));
	const folds = $derived(!isStreaming && steps.length >= FOLD_FROM);
	let unfolded = $state(false);
	const answer = $derived(all.findLastIndex((e) => e.text !== undefined));
	const shown = $derived(!folds || unfolded ? all : all.slice(answer < 0 ? all.length : answer).map((e) => ({ ...e, steps: [] })));

	// a file open on the second sheet is only a line here, its name leading to its tab
	const sheet = $derived(panel.chat !== null && panel.chat === conversationsStore.activeConversation?.id);
	const fileOf = (t: ToolStep) => (kindOf(t.name) === 'write' || kindOf(t.name) === 'edit' ? t.file?.path || arg(t, 'path') : '');

	const chosen = new SvelteMap<string, boolean>();
	const lastRun = $derived(steps.findLast((t) => kindOf(t.name) === 'run' && !!(t.preview || t.output))?.id);
	const recent = $derived(new Set(steps.slice(-3).map((t) => t.id)));
	function isOpen(t: ToolStep): boolean {
		const own = chosen.get(t.id);
		if (own !== undefined) return own;
		const state = stateOf(t);
		if (state === 'waiting' || state === 'running' || state === 'writing' || state === 'failed') return true;
		const kind = kindOf(t.name);
		if (kind === 'run') return t.id === lastRun;
		return (kind === 'write' || kind === 'edit') && (!isStreaming || recent.has(t.id));
	}

	// the thinking is one quiet margin entry; a click opens it
	const reasoning = $derived(message.reasoningContent ?? '');
	const thinking = $derived(isStreaming && !!reasoning && !message.content && !steps.length);
	let openThought = $state<boolean>();
	const thoughtOpen = $derived(openThought ?? Boolean(settingsStore.config.showThoughtInProgress));
	$effect(() => {
		if (thinking) thinkingSince(message.id);
		else thoughtFor(message.id);
	});
	const thought = $derived.by(() => {
		if (!reasoning) return undefined;
		const ms = thinking ? now() - thinkingSince(message.id) : thoughtFor(message.id);
		// a short thought still says a second
		const time = ms !== undefined ? duration(Math.max(1, Math.floor(ms / 1000)) * 1000).replace('.0 s', ' s') : '';
		return thinking ? { what: 'Thinking', detail: time } : { what: time ? `Thought for ${time}` : 'Thought', detail: '' };
	});

	// what it does now, when no step's own entry says so
	const activity = $derived.by(() => {
		const a = isStreaming ? chatStore.activity : undefined;
		if (!a || thinking || steps.some((t) => t.ok === undefined)) return undefined;
		const t = now();
		if (a.doing === 'answering' && t - chatStore.heard < 1500) return undefined;
		const secs = Math.max(0, Math.floor((t - a.since) / 1000));
		return { what: words(a), detail: secs ? duration(secs * 1000).replace('.0 s', ' s') : '' };
	});

	// a later answer may cite an earlier turn's pages
	const known = $derived(
		conversationsStore.activeMessages
			.slice(0, conversationsStore.activeMessages.indexOf(message) + 1)
			.flatMap((m) => (m.tools ?? []).flatMap((t) => t.sources ?? []))
	);
	const sources = $derived(cited(message.content, known));

	// a finger has no hover: the first tap on a citation says what it is
	let peek = $state<{ text: string; url: string } | null>(null);
	function tap(e: MouseEvent) {
		const a = (e.target as Element).closest<HTMLAnchorElement>(`a[title^="${MARK}"]`);
		if (!a || !matchMedia('(hover: none)').matches) return void (peek = null);
		e.preventDefault();
		e.stopPropagation();
		peek = { text: a.title.slice(MARK.length), url: a.href };
	}

	const t = $derived(message.timings);
	const speed = $derived(
		settingsStore.config.showMessageStats && t?.predicted_n && t.predicted_ms
			? `${t.predicted_n} tokens, ${duration(t.predicted_ms)}, ${((t.predicted_n / t.predicted_ms) * 1000).toFixed(1)} ${STATS_UNITS.TOKENS_PER_SECOND}`
			: ''
	);
	const regenerate = () => void chatStore.regenerateMessageWithBranching(message.id);
</script>

{#snippet prose(text: string | undefined)}
	{#if text !== undefined}
		<div class="zs-note nb-text assistant-response-text" {@attach isStreaming && softly}><RichContent attachments={message.extra} content={mark(text, sources)} /></div>
	{/if}
{/snippet}

{#snippet thoughtNote()}
	<button aria-expanded={thoughtOpen} class={['nb-note', thinking && 'nb-live']} onclick={() => (openThought = !thoughtOpen)} type="button">
		<span>{thought!.what}</span>
		{#if thought!.detail}<span>{thought!.detail}</span>{/if}
	</button>
{/snippet}

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions: the links inside take the keys -->
<div class="nb-reply chat-message-assistant" aria-label="Assistant message with actions" role="group" onclickcapture={tap}>
	{#if folds}
		<div class="nb-row">
			<div class="nb-margin">
				<button aria-expanded={unfolded} class="nb-note" onclick={() => (unfolded = !unfolded)} type="button">
					<span>{foldLine(steps, (t?.predicted_ms ?? 0) + (t?.prompt_ms ?? 0))}</span>
					<span>{unfolded ? 'hide' : 'show'}</span>
				</button>
			</div>
		</div>
	{/if}

	{#each shown as e, i (e.key)}
		<div class="nb-row">
			<div class="nb-margin">
				{#if i === 0 && thought}{@render thoughtNote()}{/if}
				{#if e.steps.length}
					{@const file = sheet ? fileOf(e.steps[0]) : ''}
					{@const n = note(e.steps, now(), !!file)}
					{@const key = e.steps[0].id}
					<button
						aria-expanded={file ? undefined : isOpen(e.steps[0])}
						class={['nb-note', n.live && 'nb-live', n.failed && 'nb-failed', file && 'nb-named']}
						onclick={() => (file ? panel.show(file) : chosen.set(key, !isOpen(e.steps[0])))}
						type="button"
					>
						<span>{n.what}</span>
						{#if n.detail}<span>{n.detail}</span>{/if}
					</button>
				{/if}
			</div>
			<div class="nb-body">
				{#if i === 0 && thought && thoughtOpen}<div class="nb-thought">{reasoning}</div>{/if}
				{#if !e.after}{@render prose(e.text)}{/if}
				{#if e.steps.length}
					{@const first = e.steps[0]}
					{#if isWeb(first)}
						{#if chosen.get(first.id)}
							<ul class="nb-web">
								{#each e.steps as s (s.id)}<li>{webLine(s)}</li>{/each}
							</ul>
						{/if}
					{:else if isOpen(first) && !(sheet && fileOf(first))}
						<Card {sheet} step={first} />
					{/if}
					{#if first.waiting}
						<ChatMessageActionCardPermissionRequest onDecision={(d) => chatStore.approve(first, d)} toolName={first.name} untrusted={first.reason === 'untrusted_content'} />
					{/if}
				{/if}
				{#if e.after}{@render prose(e.text)}{/if}
			</div>
		</div>
	{/each}

	{#if !shown.length && thought}
		<div class="nb-row">
			<div class="nb-margin">{@render thoughtNote()}</div>
			<div class="nb-body">{#if thoughtOpen}<div class="nb-thought">{reasoning}</div>{/if}</div>
		</div>
	{/if}

	{#if activity}
		<div class="nb-row" role="status">
			<div class="nb-margin">
				<span class="nb-note nb-live"><span>{activity.what}</span>{#if activity.detail}<span>{activity.detail}</span>{/if}</span>
			</div>
		</div>
	{/if}

	<div class="nb-row nb-after">
		<div class="nb-body">
			{#if !isStreaming && steps.length && (folds || steps.some((s) => /\.(png|jpe?g|gif|webp)$/i.test(s.file?.path ?? '')))}
				<FileList {steps} />
			{/if}
			{#if sources.length && !isStreaming}<ChatMessageSources {sources} />{/if}
			<Notice {isLast} {isStreaming} {message} />
		</div>
	</div>

	{#if !isStreaming && message.content}
		<div class="nb-actions">
			<button aria-label="Copy" onclick={() => void copyToClipboard(message.content, 'Message copied to clipboard')} title="Copy" type="button"><Copy size={15} strokeWidth={1.7} /></button>
			{#if isLast}<button aria-label="Regenerate" onclick={regenerate} title="Regenerate" type="button"><RefreshCw size={15} strokeWidth={1.7} /></button>{/if}
			{#if speed}<span>{speed}</span>{/if}
		</div>
	{/if}
</div>

{#if peek}
	<div class="zs-peek" role="dialog" aria-label="Source">
		<span>{peek.text}</span>
		<a href={peek.url} onclick={() => (peek = null)} rel="noopener noreferrer" target="_blank">Open the page</a>
	</div>
{/if}
