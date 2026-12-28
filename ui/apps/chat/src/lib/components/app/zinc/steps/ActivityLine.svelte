<script lang="ts">
	// The working line: what Zinc does now and for how long. It warms with time (grey, yellow,
	// orange); the seconds say the same without colour.
	import { LoaderCircle } from '@lucide/svelte';
	import { chatStore } from '#lib/stores/index.ts';
	import { now } from './clock.ts';
	import { words } from './activity.ts';
	import { duration } from './labels.ts';

	let { hasStep = false }: { /** the reply shows a step that is not over */ hasStep?: boolean } = $props();

	const a = $derived(chatStore.activity);
	const t = $derived(now());
	// answer text that flows is its own sign: the line waits for a pause
	const quiet = $derived(a?.doing === 'answering' && t - chatStore.heard < 1500);
	// a step under way says so on its own line: one line, not two
	const onStep = $derived(a?.doing === 'writing' || a?.doing === 'running' || a?.doing === 'waiting');
	const secs = $derived(a ? Math.max(0, Math.floor((t - a.since) / 1000)) : 0);
</script>

{#if a && !quiet && !(onStep && hasStep)}
	<div class={['zs-activity', secs >= 60 ? 'zs-hot' : secs >= 10 ? 'zs-warm' : '']} role="status">
		<LoaderCircle aria-hidden="true" class="zs-icon zs-spin" />
		<span class="zs-what">{words(a)}</span>
		<span class="zs-meta" aria-hidden="true">{duration(secs * 1000).replace('.0 s', ' s')}</span>
	</div>
{/if}
