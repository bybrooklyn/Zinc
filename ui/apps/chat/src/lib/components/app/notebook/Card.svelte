<script lang="ts">
	// What a step did, on a dark card: the file or command on the left, how it went on the right.
	import Icon from './Icon.svelte';
	import CodeView from '../zinc/steps/CodeView.svelte';
	import DiffView from '../zinc/steps/DiffView.svelte';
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
	const path = $derived(step.file?.path || arg(step, 'path'));
	const content = $derived(arg(step, 'content') || arg(step, 'new_string') || arg(step, 'new_text'));
	const asDiff = $derived(!!step.diff && (kind === 'edit' || (step.file?.removed ?? 0) > 0));

	const code = $derived(arg(step, 'code') || arg(step, 'command'));
	const shell = $derived((arg(step, 'language') || 'bash') === 'bash');
	const split = $derived(shell ? heredocs(code) : { files: [], rest: code });
	const rest = $derived(split.rest.replace(/\n+$/, ''));
	const title = $derived(rest.split('\n')[0] || step.name.replace(/_/g, ' '));
	const done = $derived(parseRun(step.preview ?? ''));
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
	// the end of the file is what was just written
	const tail = (card: HTMLElement) => {
		const frame = requestAnimationFrame(() => {
			const box = card.querySelector('.zs-scroll');
			if (box) box.scrollTop = box.scrollHeight;
		});
		return () => cancelAnimationFrame(frame);
	};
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

{#if kind === 'write' || kind === 'edit'}
	{#if !sheet}
	<div class="nb-card nb-filecard" {@attach tail}>
		{#if asDiff}
			{@render head(path, true, content || undefined, `+${step.file?.added ?? 0} −${step.file?.removed ?? 0}`)}
			<DiffView diff={step.diff!} {path} />
		{:else}
			{@render head(path, true, content || undefined)}
			{#if content && !step.dropped}<CodeView lang={path} line={22} live={writing} numbers={false} text={content} />{/if}
		{/if}
	</div>
	{/if}
{:else if kind === 'run'}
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
			{#if stdout}<div class="nb-out"><CodeView fold={12} line={22} {live} numbers={false} text={stdout} /></div>{/if}
			{#if done.stderr}<div class="nb-out"><CodeView fold={12} line={22} numbers={false} text={done.stderr.replace(/\n+$/, '')} /></div>{/if}
			{#each done.notes as n (n)}<div class="nb-state nb-pad">{n}</div>{/each}
		</div>
	{/if}
{:else if other}
	<div class="nb-card">
		{@render head(step.name.replace(/^mcp__([^_]+)__/, '$1: ').replace(/_/g, ' '), false, undefined, verdict)}
		<CodeView fold={12} line={22} numbers={false} text={other} />
	</div>
{/if}
