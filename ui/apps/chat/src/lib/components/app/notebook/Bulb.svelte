<script lang="ts">
	// The bulb in its four states; each time `run` goes up, the state's animation plays once.
	import type { Level } from '../zinc/controls.ts';

	let { level, run = 0 }: { level: Level; run?: number } = $props();

	const glow = $props.id();
	const RAYS = [-105, -70, -35, 0, 35, 70, 105];
	const SPARKS = [[-13, -7], [-6, -13], [5, -14], [13, -8], [0, -15]];
	let svg = $state<SVGSVGElement>();

	// the same element stays, so its colours can fade; the animation starts over
	$effect(() => {
		if (!run || !svg) return;
		svg.classList.remove('go');
		svg.getBoundingClientRect();
		svg.classList.add('go');
	});
</script>

<svg bind:this={svg} aria-hidden="true" class={['nb-bulb', `nb-${level}`]} fill="none" height="30" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="1.7" viewBox="0 0 32 32" width="30">
	<radialGradient id={glow}><stop offset=".35" stop-color="#ff9a4a" /><stop offset="1" stop-color="#e8843c" stop-opacity="0" /></radialGradient>
	<circle class="gw" cx="16" cy="14.5" fill="url(#{glow})" r="13" stroke="none" />
	<path class="fl" d="M12.6 19.6a6.2 6.2 0 1 1 6.8 0z" stroke="none" />
	{#each RAYS as a, i (a)}
		<path class={['ry', i % 2 === 1 && 'odd', i === 3 && 'mid']} d="M16 5.2V2.2" style="--i:{i}" transform="rotate({a} 16 14)" />
	{/each}
	{#each SPARKS as [x, y], i (i)}
		<circle class="sp" cx="16" cy="12" r="1.1" style="--x:{x}px;--y:{y}px;--i:{i}" />
	{/each}
	<g class="bo"><path d="M13.6 22.6h4.8M14.6 25.4h2.8" /><path d="M12.8 19.7a6.2 6.2 0 1 1 6.4 0c-.6.4-.8 1-.8 1.5h-4.8c0-.5-.2-1.1-.8-1.5z" /></g>
</svg>
