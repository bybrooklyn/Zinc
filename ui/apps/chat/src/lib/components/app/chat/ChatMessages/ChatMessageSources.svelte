<script lang="ts">
	// ZInC: under an answer, the pages it cites: one folded line, then title and site.
	import type { Source } from '#lib/types/index.ts';
	import { hue } from '#lib/components/app/notebook/badges.ts';
	import { site } from '#lib/components/app/zinc/steps/web.ts';

	let { sources }: { sources: Source[] } = $props();

	let open = $state(false);
	const safe = (u: string) => /^https?:/i.test(u);
	const gone = (e: Event) => ((e.currentTarget as HTMLElement).style.display = 'none');
</script>

<div class="zs-sources">
	<button aria-expanded={open} onclick={() => (open = !open)} type="button">
		<span class="zs-sites" aria-hidden="true">
			{#each sources.slice(0, 3) as s (s.url)}
				<span class="nb-fav" style:background={hue(site(s.url))}>{site(s.url)[0]?.toUpperCase()}{#if s.icon?.startsWith('/zinc/')}<img alt="" onerror={gone} src={`.${s.icon}`} />{/if}</span>
			{/each}
		</span>
		Sources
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
