<script lang="ts">
	// One quiet line: an icon and plain words; while it runs the words shimmer.
	import Icon from './Icon.svelte';
	import { hue } from './badges.ts';
	import type { Line } from './entries.ts';

	let { line, open, onclick }: { line: Line; open?: boolean; onclick?: () => void } = $props();

	// only what zn has cached, else the site's first letter
	const src = $derived(line.site?.icon?.startsWith('/zinc/') ? `.${line.site.icon}` : '');
	let gone = $state('');
</script>

<button aria-expanded={open} class={['nb-step', line.live && 'nb-live', line.failed && 'nb-failed']} {onclick} type="button">
	{#if line.site}
		<span class="nb-fav" aria-hidden="true" style:background={hue(line.site.name)}>
			{line.site.name[0]?.toUpperCase()}
			{#if src && gone !== src}<img alt="" onerror={() => (gone = src)} {src} />{/if}
		</span>
	{:else}
		<Icon name={line.icon} />
	{/if}
	<span>{line.what}</span>
</button>
