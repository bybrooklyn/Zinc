<script lang="ts">
	// A step opened by hand, on a dark card: the command on the left, how it went on the right.
	import Icon from './Icon.svelte';
	import CodeView from '../zinc/steps/CodeView.svelte';
	import { heredocs } from '../zinc/steps/heredoc.ts';
	import { arg, exitCode, kindOf, stateOf } from '../zinc/steps/labels.ts';
	import { parseRun } from '../zinc/steps/result.ts';
	import { panel } from '../zinc/panel/panel.svelte.ts';
	import { conversationsStore } from '#lib/stores/index.ts';
	import { copyToClipboard } from '#lib/utils/index.ts';
	import type { ToolStep } from '#lib/types/index.ts';
	import '../zinc/steps/steps.css';

	let { step, sheet = false }: { step: ToolStep; /** the files stand on the second sheet: not twice */ sheet?: boolean } = $props();

	const kind = $derived(kindOf(step.name));
	const state = $derived(stateOf(step));
	const live = $derived(step.ok === undefined);
	const writing = $derived(!!step.writing);

	const code = $derived(arg(step, 'code') || arg(step, 'command'));
	const shell = $derived((arg(step, 'language') || 'bash') === 'bash');
	const split = $derived(shell ? heredocs(code) : { files: [], rest: code });
	const rest = $derived(split.rest.replace(/\n+$/, ''));
	const title = $derived(rest.split('\n')[0] || step.name.replace(/_/g, ' '));
	const done = $derived(parseRun(step.preview ?? ''));
	const stderr = $derived(done.stderr.replace(/\n+$/, ''));
	const notes = $derived(done.notes.join(' '));
	const stdout = $derived((step.output ? parseRun(step.output).stdout : done.stdout).replace(/\n+$/, ''));
	const exit = $derived(exitCode(step) ?? done.exit);
	const verdict = $derived(
		live ? (state === 'waiting' ? 'waiting' : 'running') : state === 'failed' ? 'did not work' : state === 'skipped' ? 'not run' : 'worked'
	);
	const other = $derived(
		step.output || step.preview ||
			Object.entries((step.args ?? step.input ?? {}) as Record<string, unknown>)
				.filter(([k, v]) => k !== 'description' && typeof v !== 'object')
				.map(([k, v]) => `${k}: ${v}`)
				.join('\n')
	);
	const open = (p: string) => panel.open(conversationsStore.activeConversation?.id ?? '', p);
</script>

{#snippet head(name: string, file: boolean, copy: string | undefined, note = '')}
	<div class="nb-head">
		{#if file}
			<button class="nb-title" onclick={() => open(name)} title="Open {name}" type="button">{name || 'file'}</button>
		{:else}
			<span class="nb-title" title={name}>{name}</span>
		{/if}
		<span class={['nb-state', state === 'failed' && 'nb-bad', note === 'worked' && 'nb-worked']}>
			{#if note === 'worked'}<Icon name="check" size={16} />{/if}
			{note}
			{#if copy !== undefined}
				<button aria-label="Copy" class="nb-copy" onclick={() => void copyToClipboard(copy, 'Copied')} title="Copy" type="button"><Icon name="copy" size={17} /></button>
			{/if}
		</span>
	</div>
{/snippet}

{#if kind === 'run'}
	{#each sheet ? [] : split.files as f, i (i)}
		<div class="nb-card">
			{@render head(f.path, true, f.content, f.append ? 'added to the end' : '')}
			<CodeView fold={12} lang={f.path} line={22} live={writing && i === split.files.length - 1} text={f.content} />
		</div>
	{/each}
	{#if rest || stdout || done.stderr}
		<div class="nb-card">
			{@render head(title, false, undefined, verdict)}
			{#if rest.includes('\n')}
				<CodeView fold={8} lang={shell ? 'bash' : arg(step, 'language')} line={22} live={writing} numbers={false} text={rest} />
			{/if}
			{#if stdout}<div class="nb-out"><CodeView after={stderr ? '' : notes} fold={12} lang="output" line={22} {live} numbers={false} text={stdout} /></div>{/if}
			{#if stderr}<div class="nb-out"><CodeView after={notes} fold={12} lang="output" line={22} numbers={false} text={stderr} /></div>{/if}
			{#if !stdout && !stderr && notes}<div class="nb-state nb-pad">{notes}</div>{/if}
		</div>
	{/if}
{:else if other}
	<div class="nb-card">
		{@render head(step.name.replace(/^mcp__([^_]+)__/, '$1: ').replace(/_/g, ' '), false, undefined, verdict)}
		<CodeView fold={12} lang="output" line={22} numbers={false} text={other} />
	</div>
{/if}
