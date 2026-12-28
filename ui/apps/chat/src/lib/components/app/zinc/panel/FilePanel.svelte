<script lang="ts">
	// The chat's files beside it (over it on a narrow screen): a tab each, and the last output.
	import { Copy, Download, X } from '@lucide/svelte';
	import { call, saveBlob } from '#lib/services/zn.service.ts';
	import { conversationsStore, settingsStore } from '#lib/stores/index.ts';
	import { copyToClipboard } from '#lib/utils/index.ts';
	import CodeView from '../steps/CodeView.svelte';
	import { filesOf } from '../steps/files.ts';
	import { arg, kindOf } from '../steps/labels.ts';
	import { parseRun } from '../steps/result.ts';
	import { OUTPUT, panel } from './panel.svelte.ts';
	import '../steps/steps.css';

	const conv = $derived(conversationsStore.activeConversation?.id);
	const open = $derived(panel.chat !== null && panel.chat === (conv ?? ''));
	const steps = $derived(open ? conversationsStore.activeMessages.flatMap((m) => m.tools ?? []) : []);
	const files = $derived(filesOf(steps, conversationsStore.mode === 'full' ? conv : undefined));
	const run = $derived(steps.findLast((t) => kindOf(t.name) === 'run' && (t.output || t.preview)));
	const output = $derived.by(() => {
		if (!run) return '';
		const r = parseRun(run.output ?? run.preview ?? '');
		const err = parseRun(run.preview ?? '').stderr;
		return [arg(run, 'code') && `$ ${arg(run, 'code')}`, r.stdout, err].filter(Boolean).join('\n');
	});
	const file = $derived(panel.active === OUTPUT ? undefined : (files.find((f) => f.path === panel.active) ?? files.at(-1)));
	const image = $derived(!!file && /\.(png|jpe?g|gif|webp)$/i.test(file.path));
	const lines = $derived(file?.content ? file.content.split('\n').length : 0);

	// text the steps did not carry comes from zn
	let fetched = $state<{ url: string; text?: string; src?: string; error?: string }>({ url: '' });
	$effect(() => {
		const url = file && file.content === undefined && !file.writing ? file.url : undefined;
		const isImage = image;
		if (!url) return;
		let src = '';
		let gone = false;
		void call(url)
			.then(async (r) => {
				if (gone) return;
				if (isImage) fetched = { url, src: (src = URL.createObjectURL(await r.blob())) };
				else fetched = { url, text: await r.text() };
			})
			.catch(() => (fetched = { url, error: 'That file is not there any more.' }));
		return () => {
			gone = true;
			if (src) URL.revokeObjectURL(src);
		};
	});
	const got = $derived(file?.url === fetched.url ? fetched : undefined);
	const text = $derived(panel.active === OUTPUT ? output : (file?.content ?? got?.text));

	const t = $derived(conversationsStore.activeMessages.findLast((m) => m.timings?.predicted_n)?.timings);
	const speed = $derived(settingsStore.config.showMessageStats && t?.predicted_n && t.predicted_ms ? `${Math.round((t.predicted_n / t.predicted_ms) * 1000)} tok/s` : '');

	async function save() {
		if (!file) return;
		const name = file.path.split('/').pop()!;
		if (file.content !== undefined) saveBlob(new Blob([file.content]), name);
		else if (file.url) saveBlob(await (await call(file.url)).blob(), name);
	}
</script>

{#if open}
	<aside aria-label="Files" class="zs-panel nb-panel">
		<div class="zs-tabs">
			<div class="zs-tablist" role="tablist">
				{#each files as f (f.path)}
					<button aria-selected={file?.path === f.path} onclick={() => panel.show(f.path)} role="tab" title={f.path} type="button">{f.path.length > 40 ? `…/${f.path.split('/').pop()}` : f.path}</button>
				{/each}
				{#if output}
					<button aria-selected={panel.active === OUTPUT} onclick={() => panel.show(OUTPUT)} role="tab" type="button">Output</button>
				{/if}
			</div>
			<button aria-label="Copy" class="zs-get" disabled={text === undefined} onclick={() => void copyToClipboard(text!, 'Copied')} title="Copy" type="button"><Copy class="zs-icon" /></button>
			{#if file}<button aria-label="Download" class="zs-get" onclick={() => void save()} title="Download" type="button"><Download class="zs-icon" /></button>{/if}
			<button aria-label="Close files" class="zs-get" onclick={() => panel.close()} title="Close" type="button"><X class="zs-icon" /></button>
		</div>
		<div class="zs-panel-body">
			{#if image && got?.src}
				<img alt={file!.path} class="zs-img" src={got.src} />
			{:else if text !== undefined}
				{#key file?.path ?? OUTPUT}
					<CodeView fill line={22} lang={file?.path} live={!!file?.writing} numbers={panel.active !== OUTPUT} {text} />
				{/key}
			{:else}
				<p class="zs-label">{!file ? 'No files in this chat yet.' : (got?.error ?? (file.url ? 'Reading the file' : 'This file can only be read in the chat’s workspace.'))}</p>
			{/if}
		</div>
		{#if file}
			<div class="zs-foot">
				<span class={file.writing ? 'zs-writing-note' : ''}>{file.writing ? `Writing, line ${lines}` : lines ? `${lines} lines` : ''}</span>
				<span>{speed}</span>
			</div>
		{/if}
	</aside>
{/if}
