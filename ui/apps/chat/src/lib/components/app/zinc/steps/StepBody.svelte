<script lang="ts">
	// What a step did, drawn by its kind: a written file, a change, a command and its output.
	import CodeView from './CodeView.svelte';
	import DiffView from './DiffView.svelte';
	import FileHead from './FileHead.svelte';
	import { heredocs } from './heredoc.ts';
	import { arg, exitCode, kindOf } from './labels.ts';
	import { parseRun } from './result.ts';
	import type { ToolStep } from '#lib/types/index.ts';

	let { step, shown }: { step: ToolStep; /** the file the side panel shows now */ shown?: string } = $props();

	const kind = $derived(kindOf(step.name));
	const live = $derived(step.ok === undefined);
	const path = $derived(step.file?.path || arg(step, 'path'));
	const content = $derived(arg(step, 'content') || arg(step, 'new_string') || arg(step, 'new_text'));
	// an edit, or a write over an older text, is shown as the change
	const asDiff = $derived(!!step.diff && (kind === 'edit' || (step.file?.removed ?? 0) > 0));

	const code = $derived(arg(step, 'code') || arg(step, 'command'));
	const shell = $derived((arg(step, 'language') || 'bash') === 'bash');
	const split = $derived(shell ? heredocs(code) : { files: [], rest: code });
	const done = $derived(parseRun(step.preview ?? ''));
	const stdout = $derived(step.output ? parseRun(step.output).stdout : done.stdout);
	const exit = $derived(exitCode(step) ?? done.exit);

	const others = $derived(
		Object.entries((step.args ?? step.input ?? {}) as Record<string, unknown>)
			.filter(([k]) => k !== 'description')
			.map(([k, v]) => `${k}: ${typeof v === 'string' ? v : JSON.stringify(v)}`)
			.join('\n')
	);
</script>

{#if kind === 'write' || kind === 'edit'}
	{#if asDiff}
		<div class="zs-box">
			<FileHead {path} added={step.file?.added} removed={step.file?.removed} />
			<DiffView diff={step.diff!} {path} />
		</div>
	{:else if content && !step.dropped}
		<div class="zs-box">
			<FileHead {path} added={live ? undefined : step.file?.added} writing={step.writing} />
			<!-- the file beside the chat is not shown twice -->
			{#if shown !== path}<CodeView fold={12} lang={path} live={!!step.writing} text={content} />{/if}
		</div>
	{/if}
{:else if kind === 'run'}
	{#each split.files as f, i (i)}
		<div class="zs-box">
			<FileHead path={f.path} writing={step.writing} note={f.append ? 'added to the end' : undefined} />
			{#if shown !== f.path}
				<CodeView fold={12} lang={f.path} live={!!step.writing && i === split.files.length - 1} text={f.content} />
			{/if}
		</div>
	{/each}
	{#if split.rest || stdout || done.stderr || (exit !== undefined && exit !== 0)}
		<div class="zs-box">
			{#if split.rest}
				<CodeView fold={8} lang={shell ? 'bash' : arg(step, 'language')} live={!!step.writing} numbers={false} text={split.rest} />
			{/if}
			{#if stdout}
				<div class="zs-out"><CodeView fold={12} {live} numbers={false} text={stdout} /></div>
			{/if}
			{#if done.stderr}
				<div class="zs-out zs-err">
					<div class="zs-label">Errors and warnings</div>
					<CodeView fold={12} numbers={false} text={done.stderr} />
				</div>
			{/if}
			{#if exit !== undefined && exit !== 0}<div class="zs-label zs-bad">Exit code {exit}</div>{/if}
			{#each done.notes as note (note)}<div class="zs-label">{note}</div>{/each}
		</div>
	{/if}
{:else}
	{#if others && kind === 'other'}
		<div class="zs-box"><CodeView fold={12} numbers={false} text={others} /></div>
	{/if}
	{#if step.preview || step.output}
		<div class="zs-box"><CodeView fold={12} numbers={false} text={step.output || step.preview!} /></div>
	{/if}
{/if}
