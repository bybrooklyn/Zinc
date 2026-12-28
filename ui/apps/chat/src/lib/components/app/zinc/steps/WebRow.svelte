<script lang="ts">
	// Neighbouring searches and pages as one line with the sites' icons; opened, each in words.
	import { ChevronRight, LoaderCircle } from '@lucide/svelte';
	import type { ToolStep } from '#lib/types/index.ts';
	import { arg, kindOf, stateOf } from './labels.ts';
	import { icons, site, webLabel, webLine } from './web.ts';

	let { steps, open, onToggle }: { steps: ToolStep[]; open: boolean; onToggle: () => void } = $props();

	const busy = $derived(steps.some((t) => t.ok === undefined));
	const sites = $derived(icons(steps.filter((t) => kindOf(t.name) === 'fetch' || kindOf(t.name) === 'search').flatMap((t) => t.sources ?? [])));
	const gone = (e: Event) => ((e.currentTarget as HTMLElement).style.display = 'none');
</script>

<div class={['zs-step', 'zs-web', busy ? 'zs-running' : 'zs-ok', open && 'zs-open']}>
	<button aria-expanded={open} class="zs-line" onclick={onToggle} type="button">
		{#if busy}<LoaderCircle aria-hidden="true" class="zs-icon zs-spin" />
		{:else}<ChevronRight aria-hidden="true" class="zs-icon zs-chevron" />{/if}
		<span class="zs-what">{webLabel(steps)}</span>
		<span class="zs-sites" aria-hidden="true">
			{#each sites as src (src)}<img alt="" onerror={gone} src={`.${src}`} />{/each}
		</span>
	</button>
	{#if open}
		<ul class="zs-body">
			{#each steps as t (t.id)}
				<li>
					<span>{webLine(t)}</span>
					{#if stateOf(t) === 'ok' && t.sources?.length}
						<ul class="zs-pages">
							{#each kindOf(t.name) === 'fetch' ? t.sources.slice(0, 1) : t.sources as s (s.url)}
								<li>
									<a href={/^https?:/i.test(s.url) ? s.url : undefined} rel="noopener noreferrer" target="_blank">{s.title || s.url}</a>
									<span>{site(s.url || arg(t, 'url'))}</span>
								</li>
							{/each}
						</ul>
					{/if}
				</li>
			{/each}
		</ul>
	{/if}
</div>
