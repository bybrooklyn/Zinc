<script lang="ts">
	// The bulb by the field: how long Zinc thinks. A menu of four that opens out of the bulb.
	import * as Popover from '#lib/llama-ui/components/ui/popover/index.ts';
	import { deviceStore, settingsStore } from '#lib/stores/index.ts';
	import { LEVELS, levelOf, type Level } from '../zinc/controls.ts';
	import Bulb from './Bulb.svelte';
	import './think.css';

	let { disabled = false, start = false }: { disabled?: boolean; start?: boolean } = $props();

	const now = $derived(levelOf(settingsStore.config));
	const label = $derived(`Thinking: ${LEVELS.find((l) => l.level === now)!.label}`);
	let open = $state(false);
	let chosen = $state(0);
	let menu = $state<HTMLDivElement>();
	let over = $state<{ level: Level; run: number; top: number; height: number; glide: boolean }>();
	let runs = 0;
	let closing = 0;
	// on the start page it opens downward, unless a keyboard or a short window leaves no room
	let below = $state(false);
	$effect.pre(() => {
		if (!open) return;
		const bottom = document.querySelector('.nb-field')?.getBoundingClientRect().bottom ?? 0;
		below = start && (window.visualViewport?.height ?? window.innerHeight) - bottom >= 260;
	});

	const rows = () => [...(menu?.querySelectorAll<HTMLButtonElement>('button') ?? [])];
	const field = () => document.querySelector<HTMLTextAreaElement>('.nb-line textarea');

	function point(level: Level, row: HTMLElement) {
		over = { level, run: ++runs, top: row.offsetTop, height: row.offsetHeight, glide: !!over };
	}
	function pick(level: Level) {
		settingsStore.updateConfig('zincThinking', LEVELS.find((l) => l.level === level)!.value);
		chosen++;
		clearTimeout(closing);
		closing = window.setTimeout(() => (open = false), 330);
	}
	function keys(e: KeyboardEvent) {
		const step = { ArrowDown: 1, ArrowUp: -1 }[e.key];
		if (!step) return;
		e.preventDefault();
		const all = rows();
		all[(all.indexOf(document.activeElement as HTMLButtonElement) + step + all.length) % all.length]?.focus();
	}
	const focusChosen = () => rows().find((r) => r.ariaChecked === 'true')?.focus();
</script>

<Popover.Root bind:open onOpenChange={(o) => o && (over = undefined)}>
	<Popover.Trigger {disabled}>
		{#snippet child({ props })}
			<button {...props} aria-haspopup="menu" aria-label={label} class="nb-btn" {disabled} onkeydown={(e) => e.key === 'ArrowDown' && (e.preventDefault(), (over = undefined), (open = true))} title={label} type="button">
				<Bulb level={now} run={chosen} />
			</button>
		{/snippet}
	</Popover.Trigger>
	<!-- its left edge on the field's: the button stands 51 px in from it -->
	<Popover.Content
		align="start"
		alignOffset={-51}
		aria-label="Thinking"
		class="nb-think"
		onCloseAutoFocus={(e) => (e.preventDefault(), field()?.focus())}
		onOpenAutoFocus={(e) => (e.preventDefault(), requestAnimationFrame(focusChosen))}
		side={below ? 'bottom' : 'top'}
		sideOffset={19}
	>
		<div bind:this={menu} class="nb-levels" onkeydown={keys} onpointerleave={() => (over = undefined)} role="menu" tabindex="-1">
			{#if over && !deviceStore.isMobile}
				<i aria-hidden="true" class={['nb-glide', over.glide && 'nb-moves']} style:height="{over.height}px" style:translate="0 {over.top}px"></i>
			{/if}
			{#each LEVELS as l, n (l.level)}
				<button
					aria-checked={now === l.level}
					class="nb-level"
					onclick={() => pick(l.level)}
					onfocus={(e) => e.currentTarget.matches(':focus-visible') && point(l.level, e.currentTarget)}
					onpointerenter={(e) => point(l.level, e.currentTarget)}
					role="menuitemradio"
					style="--n:{n}"
					type="button"
				>
					<Bulb level={l.level} run={over?.level === l.level ? over.run : 0} />
					<span>{l.label}<small>{l.hint}</small></span>
					<svg aria-hidden="true" class="nb-check" fill="none" height="20" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2.2" viewBox="0 0 24 24" width="20"><path d="M5 12.5l4.5 4.5L19 7.5" pathLength="1" /></svg>
				</button>
			{/each}
		</div>
	</Popover.Content>
</Popover.Root>
