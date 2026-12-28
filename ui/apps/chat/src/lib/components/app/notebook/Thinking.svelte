<script lang="ts">
	// How long Zinc thinks: the bulb in the field, and the four words that stretch out of it
	// inside the field. There is one bulb; it plays the word under the mouse.
	import { tick } from 'svelte';
	import { settingsStore } from '#lib/stores/index.ts';
	import { LEVELS, levelOf, type Level } from '../zinc/controls.ts';
	import Bulb from './Bulb.svelte';
	import './think.css';

	let { disabled = false }: { disabled?: boolean } = $props();

	const now = $derived(levelOf(settingsStore.config));
	const label = $derived(`Thinking: ${LEVELS.find((l) => l.level === now)!.label}`);
	let open = $state(false);
	let under = $state<Level>();
	const shown = $derived(under ?? now);
	let run = $state(0);
	let mark = $state({ x: 0, width: 0, moves: false });
	let group = $state<HTMLDivElement>();
	let button = $state<HTMLButtonElement>();
	let closing = 0;

	const word = (level: Level) => group!.querySelector<HTMLButtonElement>(`[data-level="${level}"]`)!;
	const field = () => button?.closest('.nb-field')?.querySelector<HTMLTextAreaElement>('textarea');
	// below this width the words take the whole field, and nothing answers a passing pointer
	const narrow = () => matchMedia('(max-width: 900px)').matches;

	function highlight(level: Level, moves: boolean) {
		const w = word(level);
		mark = { x: w.offsetLeft, width: w.offsetWidth, moves };
	}
	function show(level: Level) {
		if (level === shown) return;
		under = level === now ? undefined : level;
		run++;
	}
	async function start(keyboard: boolean) {
		clearTimeout(closing);
		open = true;
		under = undefined;
		highlight(now, false);
		run++;
		if (!keyboard) return;
		await tick();
		word(now).focus();
	}
	function close(refocus: boolean) {
		clearTimeout(closing);
		if (under) run++;
		under = undefined;
		open = false;
		if (refocus) void tick().then(() => field()?.focus());
	}
	function choose(level: Level) {
		settingsStore.updateConfig('zincThinking', LEVELS.find((l) => l.level === level)!.value);
		highlight(level, true);
		if (under === level) under = undefined;
		else run++;
	}
	function arrows(e: KeyboardEvent) {
		const step = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[e.key];
		if (!open) return;
		if (step) {
			const level = LEVELS[(LEVELS.findIndex((l) => l.level === now) + step + LEVELS.length) % LEVELS.length].level;
			word(level).focus();
			choose(level);
		} else if (e.key === 'Enter' && e.target !== button) close(true);
		else return;
		e.preventDefault();
	}
	function escape(e: KeyboardEvent) {
		if (!open || e.key !== 'Escape') return;
		// it closes the words, not the reply being written
		e.preventDefault();
		e.stopPropagation();
		close(true);
	}
	function elsewhere(e: Event) {
		const t = e.target as Node;
		if (open && !group?.contains(t) && !button?.contains(t)) close(false);
	}
	function leave() {
		if (!open || group?.matches(':focus-within')) return;
		highlight(now, true);
		show(now);
	}
</script>

<svelte:window onclickcapture={elsewhere} onfocusin={(e) => open && e.target === field() && close(false)} onkeydowncapture={escape} onresize={() => open && highlight(now, false)} />

<div bind:this={group} aria-label="Thinking" class={['nb-groove', open && 'nb-open']} onkeydown={arrows} onpointerleave={leave} role="radiogroup" tabindex="-1">
	<i aria-hidden="true" class={['nb-mark', mark.moves && 'nb-moves']} style:translate="{mark.x}px" style:width="{mark.width}px"></i>
	{#each LEVELS as l, n (l.level)}
		<button
			aria-checked={now === l.level}
			class="nb-word"
			data-level={l.level}
			onclick={() => (choose(l.level), clearTimeout(closing), (closing = window.setTimeout(() => close(true), 420)))}
			onpointerenter={(e) => e.pointerType === 'mouse' && open && !narrow() && (highlight(l.level, true), show(l.level))}
			role="radio"
			style="--n:{n}"
			tabindex={open && now === l.level ? 0 : -1}
			title={l.hint}
			type="button">{l.label}</button>
	{/each}
</div>
<button
	bind:this={button}
	aria-expanded={open}
	aria-label={label}
	class="nb-btn nb-think"
	{disabled}
	onclick={(e) => (open ? close(true) : void start(e.detail === 0))}
	onkeydown={arrows}
	title={label}
	type="button"
>
	<Bulb level={shown} {run} />
</button>
