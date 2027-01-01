<script lang="ts">
	// ZInC: `show`'s pictures in a reply (docs/29): each step's shown items — pictures in a
	// grid (compare is the same grid: side by side where there is room), a draw as a chart
	// block or a mermaid diagram. The addresses are Zinc's own (/zinc/files/...), so the
	// page's image rules take them and nothing loads from elsewhere. A number and a name
	// stand under every picture: colour and layout never carry the meaning alone.
	import MarkdownContent from '#lib/components/app/content/MarkdownContent/MarkdownContent.svelte';
	import type { ToolStep } from '#lib/types/index.ts';
	import RichBlock from '../rich/RichBlock.svelte';
	import { parseRichBlock } from '../rich/rich-blocks.ts';

	let { steps }: { steps: ToolStep[] } = $props();
	const groups = $derived(steps.map((s) => s.shown ?? []).filter((g) => g.length > 0));
</script>

{#each groups as g, gi (gi)}
	<div class="zs-shown">
		{#each g as h, i (i)}
			{#if h.chart}
				{@const b = parseRichBlock(h.chart)}
				{#if b}<RichBlock block={b} />{/if}
			{:else if h.mermaid}
				<MarkdownContent content={'```mermaid\n' + h.mermaid + '\n```'} />
			{:else if h.url}
				<figure class="zs-shown-one">
					<img alt={h.label || h.caption || h.name || h.source || ''} loading="lazy" src={h.url.startsWith('/') ? `.${h.url}` : h.url} />
					<figcaption>
						<span>{i + 1}. {h.label || h.caption || h.name || h.source || ''}</span>
						{#if h.source && h.source !== (h.label || h.caption || h.name)}<span class="zs-shown-from" dir="ltr">{h.source}</span>{/if}
					</figcaption>
				</figure>
			{/if}
		{/each}
	</div>
{/each}

<style>
	.zs-shown {
		display: grid;
		grid-template-columns: repeat(auto-fill, minmax(10rem, 1fr));
		gap: 0.75rem;
		margin-block: 0.5rem;
	}
	.zs-shown-one {
		margin: 0;
		min-width: 0;
	}
	.zs-shown-one img {
		width: 100%;
		height: auto;
	}
	.zs-shown-one figcaption {
		display: flex;
		flex-direction: column;
		gap: 0.15rem;
		overflow-wrap: anywhere;
	}
	.zs-shown-from {
		opacity: 0.7;
		font-size: 0.85em;
	}
</style>
