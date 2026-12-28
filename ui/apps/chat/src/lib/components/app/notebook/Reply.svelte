<script lang="ts">
	// A reply in the order it happened: a line per step, the words between, the card of a file
	// being written. Once the answer begins, the work folds into one line above it.
	import { SvelteMap } from 'svelte/reactivity';
	import { ChevronRight, Copy, Ellipsis, RefreshCw } from '@lucide/svelte';
	import { ChatMessageSources } from '#lib/components/app/index.ts';
	import RichContent from '../zinc/rich/RichContent.svelte';
	import FileList from '../zinc/steps/FileList.svelte';
	import Notice from '../zinc/steps/Notice.svelte';
	import { words } from '../zinc/steps/activity.ts';
	import { cited, MARK, mark } from '../zinc/steps/cites.ts';
	import { now } from '../zinc/steps/clock.ts';
	import { stripNote } from '../zinc/steps/cut.ts';
	import { arg, duration, kindOf, stateOf } from '../zinc/steps/labels.ts';
	import { webLine } from '../zinc/steps/web.ts';
	import { panel } from '../zinc/panel/panel.svelte.ts';
	import { STATS_UNITS } from '#lib/constants/index.ts';
	import { chatStore, conversationsStore, settingsStore } from '#lib/stores/index.ts';
	import type { DatabaseMessage, ToolStep } from '#lib/types/index.ts';
	import { copyToClipboard } from '#lib/utils/index.ts';
	import Ask from './Ask.svelte';
	import Card from './Card.svelte';
	import Step from './Step.svelte';
	import { plainly, refused } from './ask.ts';
	import { badges } from './badges.ts';
	import { words as softly } from './motion.ts';
	import { isWeb, items, line, type Item } from './entries.ts';
	import { thoughtFor, thinkingSince, workedFor } from './thought.ts';

	let { message, isStreaming = false, isLast = false }: { message: DatabaseMessage; isStreaming?: boolean; isLast?: boolean } = $props();

	const steps = $derived(message.tools ?? []);
	const stripped = $derived(stripNote(message.content, message.parts));
	const reasoning = $derived(message.reasoningContent ?? '');
	const all = $derived(items(stripped.content, stripped.parts, steps, reasoning));

	// the answer is the words after the last step; while it streams, a short line may still be
	// only what is said before the next step, so the fold waits for more than that
	const answer = $derived(all.at(-1)?.kind === 'text' ? (all.at(-1) as Item & { kind: 'text' }) : undefined);
	const begun = $derived(!!answer && (!isStreaming || answer.text.length > 160 || answer.text.includes('\n\n')));
	const work = $derived(answer && begun ? all.slice(0, -1) : all);

	const thinking = $derived(isStreaming && chatStore.activity?.doing === 'thinking');
	$effect(() => {
		if (isStreaming && reasoning && !message.content) thinkingSince(message.id);
		else thoughtFor(message.id);
	});
	const t = $derived(message.timings);
	// a short answer without steps keeps nothing of its short thought
	const long = $derived((thoughtFor(message.id) ?? 0) >= 5000);
	const folds = $derived(begun && work.length > 0 && steps.length > 0);
	// without a step, a long thought is offered under the answer's "..."
	const pondered = $derived(!steps.length && !isStreaming && (long || reasoning.length > 600) ? reasoning.trim() : '');
	let showThought = $state(false);
	let unfolded = $state(false);

	// while it runs: since zn started; afterwards zn's own total, never a guess
	const spent = $derived.by(() => {
		if (!folds) return '';
		const ms = workedFor(message.id, isStreaming && message.began ? Date.now() - message.began : undefined, t?.total_ms);
		return ms !== undefined && ms >= 1000 ? `Worked for ${duration(Math.floor(ms / 1000) * 1000).replace('.0 s', ' s')}` : 'Worked on it';
	});

	// a file open on the second sheet is only a line here, its name leading to its tab
	const sheet = $derived(panel.chat !== null && panel.chat === conversationsStore.activeConversation?.id);
	const fileOf = (s: ToolStep) => (kindOf(s.name) === 'write' || kindOf(s.name) === 'edit' ? s.file?.path || arg(s, 'path') : '');

	const chosen = new SvelteMap<string, boolean>();
	// details open on a click; a file being written and a question to the person are open already
	const isOpen = (key: string, s: ToolStep) => chosen.get(key) ?? (stateOf(s) === 'waiting' || kindOf(s.name) === 'write' || kindOf(s.name) === 'edit');

	// what it does now, when no step's own line says so
	const activity = $derived.by(() => {
		const a = isStreaming && !begun ? chatStore.activity : undefined;
		if (!a || steps.some((s) => s.ok === undefined)) return undefined;
		if (a.doing === 'answering' && (answer || now() - chatStore.heard < 1500)) return undefined;
		return !steps.length || a.doing === 'thinking' ? 'Thinking' : words(a);
	});
	let peekThought = $state<boolean>();
	const thoughtOpen = $derived(peekThought ?? Boolean(settingsStore.config.showThoughtInProgress));
	const current = $derived(reasoning.slice(steps.at(-1)?.thoughtAt ?? 0).trim());
	// while it runs a thought is only the shimmering "Thinking" line, which leaves nothing behind
	const lines = $derived(isStreaming ? work.filter((e) => e.kind !== 'thought') : steps.length ? work : []);

	// a later answer may cite an earlier turn's pages
	const known = $derived(
		conversationsStore.activeMessages
			.slice(0, conversationsStore.activeMessages.indexOf(message) + 1)
			.flatMap((m) => (m.tools ?? []).flatMap((s) => s.sources ?? []))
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

	const speed = $derived(
		t?.predicted_n && t.predicted_ms
			? `${t.predicted_n} tokens, ${duration(t.predicted_ms)}, ${((t.predicted_n / t.predicted_ms) * 1000).toFixed(1)} ${STATS_UNITS.TOKENS_PER_SECOND}`
			: ''
	);
	let asked = $state(false);
	const regenerate = () => void chatStore.regenerateMessageWithBranching(message.id);
	// while it is written a reply keeps its height (work folding, "Thinking" leaving), so the page
	// only follows downward. Never more than fits under its question, or the screen would be empty.
	// Room left over moves on to the next turn's reply.
	function tall(el: HTMLElement) {
		const scroller = el.closest<HTMLElement>('.nb-scroll');
		if (!isStreaming || !scroller) return;
		const fits = () => Math.max(0, scroller.clientHeight - ((el.previousElementSibling as HTMLElement)?.offsetHeight ?? 0) - 100);
		let held = 0;
		const hold = () => (el.style.minHeight = `${Math.min(held, fits())}px`);
		const before = [...scroller.querySelectorAll<HTMLElement>('.nb-reply')].at(-2);
		if (before?.style.minHeight) {
			const h = before.offsetHeight;
			// room here first: the page must not be shorter even for one layout
			el.style.minHeight = `${h}px`;
			before.style.minHeight = '';
			held = h - before.offsetHeight;
			hold();
		}
		const grown = new ResizeObserver(() => {
			held = Math.max(held, el.offsetHeight);
			hold();
		});
		grown.observe(el);
		return () => grown.disconnect();
	}
</script>

{#snippet prose(text: string)}
	<div class="zs-note nb-text assistant-response-text" {@attach isStreaming && softly} {@attach badges(sources)}><RichContent attachments={message.extra} content={mark(text, sources)} /></div>
{/snippet}

{#snippet item(e: Item)}
	{#if e.kind === 'text'}
		{@render prose(e.text)}
	{:else if e.kind === 'thought'}
		<Step line={{ what: 'Thinking', icon: 'spark', live: false, failed: false }} onclick={() => chosen.set(e.key, !chosen.get(e.key))} open={!!chosen.get(e.key)} />
		{#if chosen.get(e.key)}<div class="nb-thought">{e.text}</div>{/if}
	{:else}
		{@const first = e.steps[0]}
		{@const file = sheet ? fileOf(first) : ''}
		{@const open = isWeb(first) ? !!chosen.get(e.key) : !file && isOpen(e.key, first)}
		<Step line={line(e.steps, !isStreaming)} onclick={() => { if (file) panel.show(file); chosen.set(e.key, file ? !chosen.get(e.key) : !open); }} open={file ? undefined : open} />
		<!-- opened by hand: details that open by themselves show no thought -->
		{#if e.thought && chosen.get(e.key)}<div class="nb-thought">{e.thought}</div>{/if}
		{#if first.waiting}
			<Ask onDecision={(d) => chatStore.approve(first, d)} step={first} />
		{:else if open}
			{#if refused(first) && kindOf(first.name) === 'fetch'}
				<ul class="nb-web"><li class="nb-ask-address">{plainly(arg(first, 'url'))}</li></ul>
			{:else if isWeb(first)}
				<ul class="nb-web">
					{#each e.steps as s (s.id)}<li>{webLine(s)}</li>{/each}
				</ul>
			{:else}
				<Card {sheet} step={first} />
			{/if}
		{/if}
	{/if}
{/snippet}

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions: the links inside take the keys -->
<div {@attach tall} class="nb-reply chat-message-assistant" aria-label="Assistant message with actions" role="group" onclickcapture={tap}>
	{#if folds}
		<button aria-expanded={unfolded} class="nb-worked-line" onclick={() => (unfolded = !unfolded)} type="button">
			{spent}<ChevronRight aria-hidden="true" size={15} strokeWidth={1.7} />
		</button>
	{/if}

	{#if lines.length}
		<div class={['nb-work', folds && !unfolded && 'nb-folded', isStreaming && !begun && 'nb-going']} inert={folds && !unfolded}>
			<div>
				{#each lines as e (e.key)}{@render item(e)}{/each}
			</div>
		</div>
	{/if}

	{#if activity}
		<div role="status">
			<Step line={{ what: activity, icon: 'spark', live: true, failed: false }} onclick={() => (peekThought = !thoughtOpen)} open={thoughtOpen} />
			{#if thoughtOpen && current && activity === 'Thinking'}<div class="nb-thought">{current}</div>{/if}
		</div>
	{/if}

	{#if answer && begun}{@render prose(answer.text)}{/if}

	{#if !isStreaming && steps.some((s) => /\.(png|jpe?g|gif|webp)$/i.test(s.file?.path ?? ''))}
		<FileList {steps} />
	{/if}
	<Notice {isLast} {isStreaming} {message} />

	{#if !isStreaming && message.content}
		<div class={["nb-actions", !asked && !steps.length && !sources.length && message.content.length < 160 && "nb-quiet"]}>
			<button aria-label="Copy" onclick={() => void copyToClipboard(message.content, 'Message copied to clipboard')} title="Copy" type="button"><Copy size={18} strokeWidth={1.7} /></button>
			{#if isLast}<button aria-label="Try again" onclick={regenerate} title="Try again" type="button"><RefreshCw size={18} strokeWidth={1.7} /></button>{/if}
			{#if pondered || (speed && !settingsStore.config.showMessageStats)}<button aria-expanded={asked} aria-label="More" onclick={() => (asked = !asked)} title="More" type="button"><Ellipsis size={18} strokeWidth={1.7} /></button>{/if}
			{#if sources.length}<ChatMessageSources {sources} />{/if}
			{#if asked && pondered}<button class="nb-show-thought" aria-expanded={showThought} onclick={() => (showThought = !showThought)} type="button">{showThought ? 'Hide thinking' : 'Show thinking'}</button>{/if}
			{#if speed && (asked || settingsStore.config.showMessageStats)}<span class="nb-figures">{speed}</span>{/if}
		</div>
		{#if asked && showThought && pondered}<div class="nb-thought nb-after">{pondered}</div>{/if}
	{/if}
</div>

{#if peek}
	<div class="zs-peek" role="dialog" aria-label="Source">
		<span>{peek.text}</span>
		<a href={peek.url} onclick={() => (peek = null)} rel="noopener noreferrer" target="_blank">Open the page</a>
	</div>
{/if}
