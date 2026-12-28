<script lang="ts">
	// ZInC: one button for how long Zinc thinks and what it may do; a sheet on a phone.
	import { Button } from '#lib/llama-ui/components/ui/button/index.ts';
	import * as Drawer from '#lib/llama-ui/components/ui/drawer/index.ts';
	import * as Popover from '#lib/llama-ui/components/ui/popover/index.ts';
	import { Switch } from '#lib/llama-ui/components/ui/switch/index.ts';
	import { CodeXml, FileText, Globe, Lightbulb, Plug, ShieldQuestion, SlidersHorizontal } from '@lucide/svelte';
	import { conversationsStore, deviceStore, settingsStore } from '#lib/stores/index.ts';
	import { GROUPS, LEVELS, may, setMay, word } from './controls.ts';

	let { disabled = false }: { disabled?: boolean } = $props();

	const ICONS = { apps: Plug, code: CodeXml, files: FileText, web: Globe };
	const c = $derived(settingsStore.config);
	const tools = $derived(conversationsStore.mode === 'full');
	const allowed = $derived(may(c));
	const decides = $derived(!LEVELS.some((l) => l.value === c.zincThinking));
	const level = $derived(decides ? 2 : LEVELS.findIndex((l) => l.value === c.zincThinking));
	let open = $state(false);
</script>

{#snippet trigger(props: Record<string, unknown>)}
	<Button
		{...props}
		aria-label="Thinking and tools: {word(c, tools)}"
		class="h-7 gap-1.5 rounded-md px-2! text-caption backdrop-blur-none! max-md:h-8"
		{disabled}
		variant="ghost"
	>
		<SlidersHorizontal class="size-3.5 shrink-0" />
		{word(c, tools)}
	</Button>
{/snippet}

{#snippet row(Icon: typeof Globe, label: string, checked: boolean, set: (on: boolean) => void, hint = '')}
	<label class="flex min-h-11 cursor-pointer items-center gap-3 px-2 py-1">
		<Icon aria-hidden="true" class="size-4 shrink-0" />
		<span class="flex min-w-0 flex-1 flex-col text-body-sm">
			{label}
			{#if hint}<span class="text-caption text-muted-foreground">{hint}</span>{/if}
		</span>
		<Switch aria-label={label} {checked} class="data-[state=checked]:bg-(--action-primary)!" onCheckedChange={set} size="md" />
	</label>
{/snippet}

{#snippet panel()}
	<div class="flex flex-col">
		<h3 class="px-2 pt-1 pb-1 text-caption text-muted-foreground">Thinking</h3>
		{@render row(Lightbulb, 'Zinc decides', decides, (on) => settingsStore.updateConfig('zincThinking', on ? 'auto' : 'medium'), 'As much as the question needs')}
		<div class="px-2 pb-2">
			<input
				aria-label="How long Zinc thinks"
				aria-valuetext={LEVELS[level].label}
				class="zinc-range w-full"
				disabled={decides}
				max={LEVELS.length - 1}
				min="0"
				oninput={(e) => settingsStore.updateConfig('zincThinking', LEVELS[Number(e.currentTarget.value)].value)}
				step="1"
				type="range"
				value={level}
			/>
			<div class="flex justify-between text-caption text-muted-foreground">
				<span>Off</span><span>{decides || level === 0 || level === 4 ? 'Medium' : LEVELS[level].label}</span><span>Very high</span>
			</div>
		</div>
		{#if tools}
			<h3 class="px-2 pt-2 pb-1 text-caption text-muted-foreground">Zinc may</h3>
			{#each GROUPS as g (g.key)}
				{@render row(ICONS[g.key], g.label, allowed[g.key], (on) => settingsStore.updateMultipleConfig(setMay(c, g.key, on)))}
			{/each}
			<div class="my-1 border-t border-border/60"></div>
			{@render row(ShieldQuestion, 'Ask before each step', c.zincToolMode === 'manual', (on) => settingsStore.updateConfig('zincToolMode', on ? 'manual' : 'auto'))}
		{/if}
	</div>
{/snippet}

{#if deviceStore.isMobile}
	{@render trigger({ onclick: () => (open = true) })}
	<Drawer.Root bind:open>
		<Drawer.Content>
			<Drawer.Header><Drawer.Title>Thinking and tools</Drawer.Title></Drawer.Header>
			<div class="overflow-y-auto px-2 pb-6">{@render panel()}</div>
		</Drawer.Content>
	</Drawer.Root>
{:else}
	<Popover.Root bind:open>
		<Popover.Trigger {disabled}>
			{#snippet child({ props })}
				{@render trigger(props)}
			{/snippet}
		</Popover.Trigger>
		<Popover.Content align="end" class="max-h-[75dvh] w-80 overflow-y-auto p-2">{@render panel()}</Popover.Content>
	</Popover.Root>
{/if}

<style>
	.zinc-range { accent-color: var(--action-primary); height: 1.75rem; cursor: pointer; }
	.zinc-range:disabled { opacity: 0.45; cursor: default; }
</style>
