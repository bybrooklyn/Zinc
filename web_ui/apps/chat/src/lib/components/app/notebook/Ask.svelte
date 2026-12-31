<script lang="ts">
	// One card for a call that waits for a yes.
	import { question } from './ask.ts';
	import type { ToolStep } from '#lib/types/index.ts';

	let { step, onDecision }: { step: ToolStep; onDecision: (d: 'allow' | 'deny' | 'always') => void } = $props();
	const q = $derived(question(step));
</script>

<div class="nb-ask" role="group" aria-label={q.title}>
	<p class="nb-ask-title">{q.title}</p>
	{#if q.why}<p class="nb-ask-note">{q.why}</p>{/if}
	{#if q.address}<p class="nb-ask-address" dir="ltr">{q.address}</p>{/if}
	{#each q.detail as [name, value] (name)}
		<p class="nb-ask-name">{name.replace(/_/g, ' ')}</p>
		<pre>{value}</pre>
	{/each}
	{#if q.note}<p class="nb-ask-note">{q.note}</p>{/if}
	<div class="nb-ask-buttons">
		<button class="nb-ask-yes" onclick={() => onDecision('allow')} type="button">{q.yes}</button>
		{#if q.always}<button onclick={() => onDecision('always')} type="button">{q.always}</button>{/if}
		<button class="nb-ask-no" onclick={() => onDecision('deny')} type="button">{q.no}</button>
	</div>
</div>
