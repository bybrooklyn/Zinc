<script lang="ts">
	// One card for a call that waits for a yes — or, for `show` choose, for a picture to be picked.
	import { question } from './ask.ts';
	import type { ToolStep } from '#lib/types/index.ts';

	let { step, onDecision }: { step: ToolStep; onDecision: (d: 'allow' | 'deny' | 'always', note?: string) => void } = $props();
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
	{#if q.pictures}
		<div class="nb-ask-pictures">
			{#each q.pictures as p (p.n)}
				<button class="nb-ask-picture" onclick={() => onDecision('allow', p.label)} type="button">
					{#if p.url}<img alt={p.label} loading="lazy" src={p.url.startsWith('/') ? `.${p.url}` : p.url} />{/if}
					<span>{p.n}. {p.label}</span>
					{#if p.caption && p.caption !== p.label}<span class="nb-ask-note">{p.caption}</span>{/if}
				</button>
			{/each}
		</div>
	{/if}
	<div class="nb-ask-buttons">
		{#if !q.pictures}<button class="nb-ask-yes" onclick={() => onDecision('allow')} type="button">{q.yes}</button>{/if}
		{#if q.always}<button onclick={() => onDecision('always')} type="button">{q.always}</button>{/if}
		<button class="nb-ask-no" onclick={() => onDecision('deny')} type="button">{q.no}</button>
	</div>
</div>

<style>
	.nb-ask-pictures {
		display: grid;
		grid-template-columns: repeat(auto-fill, minmax(8rem, 1fr));
		gap: 0.5rem;
		margin-block: 0.5rem;
	}
	.nb-ask-picture {
		display: flex;
		flex-direction: column;
		gap: 0.25rem;
		min-width: 0;
		padding: 0.4rem;
		text-align: left;
		overflow-wrap: anywhere;
	}
	.nb-ask-picture img {
		width: 100%;
		height: auto;
	}
</style>
