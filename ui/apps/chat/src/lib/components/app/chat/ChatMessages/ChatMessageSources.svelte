<script lang="ts">
	// ZInC: under an answer, the pages it cites: one folded line, then title and site.
	import { ChevronRight } from '@lucide/svelte';
	import type { Source } from '#lib/types/index.ts';
	import { icons, site } from '#lib/components/app/zinc/steps/web.ts';

	let { sources }: { sources: Source[] } = $props();

	let open = $state(false);
	const sites = $derived(icons(sources));
	const safe = (u: string) => /^https?:/i.test(u);
	const gone = (e: Event) => ((e.currentTarget as HTMLElement).style.display = 'none');
</script>

<div class="zs-sources">
	<button aria-expanded={open} onclick={() => (open = !open)} type="button">
		<ChevronRight aria-hidden="true" class={['size-3.5 transition-transform', open && 'rotate-90']} />
		{sources.length === 1 ? '1 source' : `${sources.length} sources`}
		<span class="zs-sites" aria-hidden="true">
			{#each sites as src (src)}<img alt="" onerror={gone} src={`.${src}`} />{/each}
		</span>
	</button>
	{#if open}
		<ol>
			{#each sources as s (s.url)}
				<li>
					<a href={safe(s.url) ? s.url : undefined} rel="noopener noreferrer" target="_blank">{s.title || s.url} · {site(s.url)}</a>
				</li>
			{/each}
		</ol>
	{/if}
</div>
