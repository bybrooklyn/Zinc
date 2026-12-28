<script lang="ts">
	// The bulb by the field: how long Zinc thinks. A menu of four that opens out of the bulb. The
	// menu is always on the page and moves by transitions, so neither way is ever cut short.
	import { tick } from 'svelte';
	import { deviceStore, settingsStore } from '#lib/stores/index.ts';
	import { LEVELS, levelOf, type Level } from '../zinc/controls.ts';
	import Bulb from './Bulb.svelte';
	import './think.css';

	let { disabled = false, start = false }: { disabled?: boolean; start?: boolean } = $props();

	const now = $derived(levelOf(settingsStore.config));
	const label = $derived(`Thinking: ${LEVELS.find((l) => l.level === now)!.label}`);
	let open = $state(false);
	let chosen = $state(0);
	let button = $state<HTMLButtonElement>();
	let menu = $state<HTMLDivElement>();
	let over = $state<{ level: Level; run: number; top: number; height: number; glide: boolean }>();
	let runs = 0;
	let closing = 0;
	// on the start page it opens downward, unless a keyboard or a short window leaves no room
	let below = $state(false);
	let room = $state(400);

	const rows = () => [...(menu?.querySelectorAll<HTMLButtonElement>('button') ?? [])];
	const field = () => button?.closest('.nb-field')?.querySelector<HTMLTextAreaElement>('textarea');
	const focusChosen = () => rows().find((r) => r.ariaChecked === 'true')?.focus();

	async function show(keyboard: boolean) {
		const box = button!.closest('.nb-field')!.getBoundingClientRect();
		const under = (window.visualViewport?.height ?? window.innerHeight) - box.bottom;
		below = start && under >= 260;
		room = (below ? under : box.top) - 18;
		clearTimeout(closing);
		over = undefined;
		open = true;
		if (!keyboard) return;
		await tick();
		focusChosen();
	}
	function hide(refocus: boolean) {
		clearTimeout(closing);
		open = false;
		if (refocus) field()?.focus({ preventScroll: true });
	}
	function point(level: Level, row: HTMLElement) {
		over = { level, run: ++runs, top: row.offsetTop, height: row.offsetHeight, glide: !!over };
	}
	function pick(level: Level) {
		settingsStore.updateConfig('zincThinking', LEVELS.find((l) => l.level === level)!.value);
		chosen++;
		clearTimeout(closing);
		closing = window.setTimeout(() => hide(true), 330);
	}
	function keys(e: KeyboardEvent) {
		const step = { ArrowDown: 1, ArrowUp: -1 }[e.key];
		if (!step) return;
		e.preventDefault();
		if (!open) return void (e.key === 'ArrowDown' && show(true));
		const all = rows();
		const at = all.indexOf(document.activeElement as HTMLButtonElement);
		if (at < 0) focusChosen();
		else all[(at + step + all.length) % all.length].focus();
	}
	const inside = (t: EventTarget | null) => !!t && (menu?.contains(t as Node) || button?.contains(t as Node));
	function escape(e: KeyboardEvent) {
		if (!open || e.key !== 'Escape') return;
		// closes the menu only, not the reply being written
		e.preventDefault();
		e.stopPropagation();
		hide(true);
	}
</script>

<svelte:window onclickcapture={(e) => open && !inside(e.target) && hide(false)} onfocusin={(e) => open && !inside(e.target) && hide(false)} onkeydowncapture={escape} onresize={() => open && hide(false)} />

<button
	bind:this={button}
	aria-expanded={open}
	aria-haspopup="menu"
	aria-label={label}
	class="nb-btn"
	{disabled}
	onclick={(e) => (open ? hide(true) : void show(e.detail === 0))}
	onkeydown={keys}
	title={label}
	type="button"
>
	<Bulb level={now} run={chosen} />
</button>
<div class={['nb-think', open && 'nb-open']} data-side={below ? 'bottom' : 'top'} data-state={open ? 'open' : 'closed'} style:max-height="{room}px">
	<div bind:this={menu} aria-label="Thinking" class="nb-levels" onkeydown={keys} onpointerleave={() => (over = undefined)} role="menu" tabindex="-1">
		{#if over && !deviceStore.isMobile}
			<i aria-hidden="true" class={['nb-glide', over.glide && 'nb-moves']} style:height="{over.height}px" style:translate="0 {over.top}px"></i>
		{/if}
		{#each LEVELS as l, n (l.level)}
			<button
				aria-checked={now === l.level}
				class="nb-level"
				onclick={() => pick(l.level)}
				onfocus={(e) => e.currentTarget.matches(':focus-visible') && point(l.level, e.currentTarget)}
				onpointerenter={(e) => e.pointerType === 'mouse' && point(l.level, e.currentTarget)}
				role="menuitemradio"
				style="--n:{n}"
				tabindex="-1"
				type="button"
			>
				<Bulb level={l.level} run={over?.level === l.level ? over.run : 0} />
				<span>{l.label}<small>{l.hint}</small></span>
				<svg aria-hidden="true" class="nb-check" fill="none" height="20" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2.2" viewBox="0 0 24 24" width="20"><path d="M5 12.5l4.5 4.5L19 7.5" pathLength="1" /></svg>
			</button>
		{/each}
	</div>
</div>
