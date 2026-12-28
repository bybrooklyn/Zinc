<script lang="ts">
	// A reply in the order it happened. A finished turn with many steps folds them, and the
	// notes made on the way, into one line; the answer stays.
	import { SvelteMap } from 'svelte/reactivity';
	import { ChevronRight } from '@lucide/svelte';
	import RichContent from '../rich/RichContent.svelte';
	import { panel } from '../panel/panel.svelte.ts';
	import { conversationsStore } from '#lib/stores/index.ts';
	import type { DatabaseMessage, Source, ToolStep } from '#lib/types/index.ts';
	import Step from './Step.svelte';
	import { stripNote } from './cut.ts';
	import { foldLine, groupLabel, kindOf, rows, stateOf } from './labels.ts';
	import { segments } from './timeline.ts';
	import WebRow from './WebRow.svelte';
	import { MARK, mark } from './cites.ts';
	import './steps.css';

	let { message, isStreaming = false, sources = [] }: { message: DatabaseMessage; isStreaming?: boolean; /** every page the chat may cite */ sources?: Source[] } = $props();

	// a finger has no hover: the first tap on a citation says what it is
	let peek = $state<{ text: string; url: string } | null>(null);
	function tap(e: MouseEvent) {
		const a = (e.target as Element).closest<HTMLAnchorElement>(`a[title^="${MARK}"]`);
		if (!a || !matchMedia('(hover: none)').matches) return void (peek = null);
		e.preventDefault();
		e.stopPropagation();
		peek = { text: a.title.slice(MARK.length), url: a.href };
	}

	/** steps from which a finished turn folds, and how many stay open while one runs */
	const FOLD_FROM = 3;
	const KEEP_OPEN = 3;

	const steps = $derived(message.tools ?? []);
	const stripped = $derived(stripNote(message.content, message.parts));
	const parts = $derived(segments(stripped.content, stripped.parts, steps));
	const folds = $derived(!isStreaming && steps.length >= FOLD_FROM);
	// the answer is the last thing said; what was noted on the way folds with the steps
	const answer = $derived(parts.findLastIndex((p) => p.kind === 'text'));
	let unfolded = $state(false);
	const chosen = new SvelteMap<string, boolean>();
	const recent = $derived(new Set(steps.slice(-KEEP_OPEN).map((t) => t.id)));
	const shown = $derived(panel.chat && panel.chat === conversationsStore.activeConversation?.id ? panel.active : undefined);

	function isOpen(t: ToolStep): boolean {
		const own = chosen.get(t.id);
		if (own !== undefined) return own;
		if (t.waiting) return true;
		const kind = kindOf(t.name);
		const rich = kind === 'write' || kind === 'edit' || kind === 'run';
		if (isStreaming) return rich && recent.has(t.id);
		// a finished short turn keeps its files and failures in sight
		return !folds && (rich || stateOf(t) === 'failed');
	}
	const toggle = (t: ToolStep) => chosen.set(t.id, !isOpen(t));
</script>

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions: the links inside take the keys -->
<div class="zs-timeline" onclickcapture={tap}>
	<div class="zs-flow">
		{#if folds}
			<button aria-expanded={unfolded} class="zs-fold" onclick={() => (unfolded = !unfolded)} type="button">
				<ChevronRight aria-hidden="true" class="zs-icon" />
				{foldLine(steps, (message.timings?.predicted_ms ?? 0) + (message.timings?.prompt_ms ?? 0))}
			</button>
		{/if}
		{#each parts as part, i (i)}
			{#if part.kind === 'text' && (!folds || unfolded || i === answer)}
				<div class="zs-note assistant-response-text">
					<RichContent attachments={message.extra} content={mark(part.text, sources)} />
				</div>
			{:else if part.kind === 'steps' && (!folds || unfolded)}
				<div class="zs-steps">
					{#each rows(part.steps) as row (row.kind === 'one' ? row.step.id : `g${row.steps[0].id}`)}
						{#if row.kind === 'web'}
							{@const key = `w${row.steps[0].id}`}
							<WebRow onToggle={() => chosen.set(key, !chosen.get(key))} open={!!chosen.get(key)} steps={row.steps} />
						{:else if row.kind === 'one'}
							<Step onToggle={() => toggle(row.step)} open={isOpen(row.step)} {shown} step={row.step} />
						{:else}
							{@const key = `g${row.steps[0].id}`}
							<div class="zs-step">
								<button aria-expanded={!!chosen.get(key)} class="zs-line" onclick={() => chosen.set(key, !chosen.get(key))} type="button">
									<ChevronRight aria-hidden="true" class="zs-icon zs-chevron" />
									<span class="zs-what">{groupLabel(row.of, row.steps.length)}</span>
								</button>
							</div>
							{#if chosen.get(key)}
								{#each row.steps as t (t.id)}
									<Step onToggle={() => toggle(t)} open={isOpen(t)} {shown} step={t} />
								{/each}
							{/if}
						{/if}
					{/each}
				</div>
			{/if}
		{/each}
	</div>
</div>
{#if peek}
	<div class="zs-peek" role="dialog" aria-label="Source">
		<span>{peek.text}</span>
		<a href={peek.url} onclick={() => (peek = null)} rel="noopener noreferrer" target="_blank">Open the page</a>
	</div>
{/if}
