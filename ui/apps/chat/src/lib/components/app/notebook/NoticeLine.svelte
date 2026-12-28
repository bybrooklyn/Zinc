<script lang="ts">
	// The one line above the field. The region is always there, so what comes is read out.
	import { CircleAlert } from '@lucide/svelte';
	import { notices } from './notices.svelte.ts';

	const n = $derived(notices.now);
</script>

<div aria-live="polite" class="nb-said" role="status">
	{#if n}
		<CircleAlert aria-hidden="true" size={15} strokeWidth={1.7} />
		<span>{n.text}</span>
		{#if n.action}<button onclick={n.action.run} type="button">{n.action.label}</button>{/if}
		{#if n.detail}
			<details><summary>Details</summary><code>{n.detail}</code></details>
		{/if}
	{/if}
</div>

<style>
	.nb-said { display: flex; flex: 1; min-width: 0; align-items: center; gap: 8px; height: 30px; padding-left: 12px; color: var(--nb-dim); }
	span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
	.nb-said :global(svg) { flex: none; }
	button, summary { flex: none; color: var(--nb-text); text-decoration: underline; text-underline-offset: 3px; cursor: pointer; }
	details { position: relative; flex: none; }
	summary { list-style: none; color: var(--nb-dim); }
	code { position: absolute; bottom: 100%; left: 0; z-index: 3; width: max-content; max-width: min(420px, 70vw); padding: 8px 10px; border-radius: 10px; background: var(--nb-field); font: 12.5px/1.5 var(--nb-mono); white-space: pre-wrap; overflow-wrap: anywhere; }
	@media (max-width: 767px) { .nb-said { font-size: 13px; padding-left: 4px; } }
</style>
