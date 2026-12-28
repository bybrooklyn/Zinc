<script lang="ts">
	// One button by the field for how long Zinc thinks; a sheet on a phone. Its tools are always on.
	import * as Drawer from '#lib/llama-ui/components/ui/drawer/index.ts';
	import * as Popover from '#lib/llama-ui/components/ui/popover/index.ts';
	import { Switch } from '#lib/llama-ui/components/ui/switch/index.ts';
	import { Lightbulb } from '@lucide/svelte';
	import { deviceStore, settingsStore } from '#lib/stores/index.ts';
	import { LEVELS, word } from '../zinc/controls.ts';
	import Icon from './Icon.svelte';

	let { disabled = false, start = false }: { disabled?: boolean; /** on the start page it opens downward, clear of the line above */ start?: boolean } = $props();

	const c = $derived(settingsStore.config);
	const decides = $derived(!LEVELS.some((l) => l.value === c.zincThinking));
	const level = $derived(decides ? 2 : LEVELS.findIndex((l) => l.value === c.zincThinking));
	const changed = $derived(word(c) !== 'Auto');
	const pick = (n: number) => settingsStore.updateConfig('zincThinking', LEVELS[n].value);
	let open = $state(false);
</script>

{#snippet trigger(props: Record<string, unknown>)}
	<button {...props} aria-label="Thinking" class="nb-btn" {disabled} title={changed ? word(c) : 'Thinking'} type="button">
		<Icon name="options" />
		{#if changed}<span aria-hidden="true" class="nb-changed"></span>{/if}
	</button>
{/snippet}

{#snippet row(Picture: typeof Lightbulb, label: string, checked: boolean, set: (on: boolean) => void, hint = '')}
	<label class="nb-opt">
		<Picture aria-hidden="true" size={20} strokeWidth={1.7} />
		<span>{label}{#if hint}<small>{hint}</small>{/if}</span>
		<Switch aria-label={label} {checked} onCheckedChange={set} />
	</label>
{/snippet}

{#snippet panel()}
	<h3>Thinking</h3>
	{@render row(Lightbulb, 'Zinc decides', decides, (on) => settingsStore.updateConfig('zincThinking', on ? 'auto' : 'medium'), 'As much as the question needs')}
	<!-- faint while Zinc decides; touching it takes over -->
	<div class={['nb-slide', decides && 'nb-faint']}>
		<input
			aria-label="How long Zinc thinks"
			aria-valuetext={decides ? 'Zinc decides' : LEVELS[level].label}
			max={LEVELS.length - 1}
			min="0"
			oninput={(e) => pick(Number(e.currentTarget.value))}
			onpointerdown={(e) => decides && pick(Number(e.currentTarget.value))}
			step="1"
			style:--at="{(level / (LEVELS.length - 1)) * 100}%"
			type="range"
			value={level}
		/>
		<div aria-hidden="true"><span>Off</span><span>{decides || level === 0 || level === 4 ? 'Medium' : LEVELS[level].label}</span><span>Very high</span></div>
	</div>
{/snippet}

{#if deviceStore.isMobile}
	{@render trigger({ onclick: () => (open = true), 'aria-expanded': open })}
	<Drawer.Root bind:open>
		<Drawer.Content class="nb-opts nb-opts-sheet">
			<Drawer.Title class="sr-only">Thinking</Drawer.Title>
			<div>{@render panel()}</div>
		</Drawer.Content>
	</Drawer.Root>
{:else}
	<Popover.Root bind:open>
		<Popover.Trigger {disabled}>
			{#snippet child({ props })}
				{@render trigger(props)}
			{/snippet}
		</Popover.Trigger>
		<!-- its right edge on the field's: the button stands 53 px in from it -->
		<Popover.Content align="start" alignOffset={-51} aria-label="Thinking" class="nb-opts" side={start ? 'bottom' : 'top'} sideOffset={19}>{@render panel()}</Popover.Content>
	</Popover.Root>
{/if}
