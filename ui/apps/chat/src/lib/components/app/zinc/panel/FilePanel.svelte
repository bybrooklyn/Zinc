<script lang="ts">
	// The chat's files beside it (over it on a narrow screen): a tab each, and the last output.
	import { Copy, Download, FolderTree, X } from '@lucide/svelte';
	import Tree from './Tree.svelte';
	import { buildPage, isPage } from './page.ts';
	import { zip } from './zip.ts';
	import { tick } from 'svelte';
	import { call, saveBlob } from '#lib/services/zn.service.ts';
	import { conversationsStore, settingsStore } from '#lib/stores/index.ts';
	import { copyToClipboard } from '#lib/utils/index.ts';
	import CodeView from '../steps/CodeView.svelte';
	import { filesOf, isBuildOutput } from '../steps/files.ts';
	import { slide, unpin } from './slide.ts';
	import { findLines } from './find.ts';
	import { arg, kindOf } from '../steps/labels.ts';
	import { parseRun } from '../steps/result.ts';
	import { OUTPUT, panel } from './panel.svelte.ts';
	import '../steps/steps.css';

	const conv = $derived(conversationsStore.activeConversation?.id);
	const open = $derived(panel.chat !== null && panel.chat === (conv ?? ''));
	const steps = $derived(open ? conversationsStore.activeMessages.flatMap((m) => m.tools ?? []) : []);
	const every = $derived(filesOf(steps, conversationsStore.mode === 'full' ? conv : undefined));
	// what a build left behind has no tab, unless the whole list was asked for
	const files = $derived(panel.all ? every : every.filter((f) => f.tool || f.path === panel.active || !isBuildOutput(f.path)));
	const run = $derived(steps.findLast((t) => kindOf(t.name) === 'run' && (t.output || t.preview)));
	const output = $derived.by(() => {
		if (!run) return '';
		const r = parseRun(run.output ?? run.preview ?? '');
		const err = parseRun(run.preview ?? '').stderr;
		return [arg(run, 'code') && `$ ${arg(run, 'code')}`, r.stdout, err].filter(Boolean).join('\n');
	});
	const file = $derived(panel.active === OUTPUT ? undefined : (files.find((f) => f.path === panel.active) ?? files.reduce<(typeof files)[number] | undefined>((a, b) => (!a || b.at > a.at ? b : a), undefined)));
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

	// the open tab is in view (the list alone scrolls: nothing around it may move)
	let tabs = $state<HTMLDivElement>();
	$effect(() => {
		void file?.path;
		void files.length;
		const tab = tabs?.querySelector<HTMLElement>('[aria-selected="true"]');
		if (!tabs || !tab) return;
		const list = tabs.getBoundingClientRect();
		const at = tab.getBoundingClientRect();
		if (at.left < list.left) tabs.scrollLeft += at.left - list.left;
		else if (at.right > list.right) tabs.scrollLeft += Math.min(at.right - list.right, at.left - list.left);
	});

	// Ctrl+F while the sheet has the focus searches the code
	let finding = $state(false);
	let query = $state('');
	let hit = $state(0);
	let box = $state<HTMLInputElement>();
	const found = $derived(finding && text !== undefined ? findLines(text, query) : []);
	const current = $derived(found.length ? found[((hit % found.length) + found.length) % found.length] : undefined);
	function settled(e: Event) {
		unpin();
		(e.currentTarget as HTMLElement).style.marginRight = '';
	}
	const jump = $derived(current === undefined ? panel.jump : { line: current });
	async function keys(e: KeyboardEvent) {
		if ((e.ctrlKey || e.metaKey) && !e.shiftKey && e.key.toLowerCase() === 'f') {
			e.preventDefault();
			finding = true;
			await tick();
			box?.select();
		} else if (finding && e.key === 'Escape') {
			e.preventDefault();
			e.stopPropagation();
			finding = false;
			(e.currentTarget as HTMLElement).focus();
		}
	}
	function step(e: KeyboardEvent) {
		if (e.key !== 'Enter') return;
		e.preventDefault();
		hit += e.shiftKey ? -1 : 1;
	}

	// the width is dragged at the seam and remembered; twice clicked, the usual one
	const WIDTH = 'zincPanelWidth';
	let width = $state(Number(localStorage.getItem(WIDTH)) || 0);
	const fit = (w: number) => Math.round(Math.min(Math.max(w, 360), window.innerWidth * 0.7));
	function setWidth(w: number) {
		width = w ? fit(w) : 0;
		if (width) localStorage.setItem(WIDTH, String(width));
		else localStorage.removeItem(WIDTH);
	}
	function drag(e: PointerEvent) {
		const handle = e.currentTarget as HTMLElement;
		e.preventDefault();
		handle.setPointerCapture(e.pointerId);
		const move = (m: PointerEvent) => (width = fit(window.innerWidth - m.clientX));
		handle.addEventListener('pointermove', move);
		handle.addEventListener('lostpointercapture', () => (handle.removeEventListener('pointermove', move), setWidth(width)), { once: true });
	}
	const nudge = (e: KeyboardEvent) => {
		const by = { ArrowLeft: 40, ArrowRight: -40 }[e.key];
		if (by) (e.preventDefault(), setWidth((e.currentTarget as HTMLElement).parentElement!.offsetWidth + by));
	};

	// everything the chat made, but for what a build left behind
	const made = $derived(every.filter((f) => f.tool || !isBuildOutput(f.path)));
	let tree = $state(false);
	/** a file of this chat as it is now; else what its step carried */
	async function read(path: string): Promise<Blob | undefined> {
		const known = every.find((x) => x.path === path);
		const url = known?.url ?? (conversationsStore.mode === 'full' && conv ? `/zinc/files/w/${conv}/${path.split('/').map(encodeURIComponent).join('/')}` : undefined);
		try {
			if (url) return await (await call(url)).blob();
		} catch {
			// not there any more
		}
		return known?.content === undefined ? undefined : new Blob([known.content]);
	}
	async function saveAll() {
		const files = [];
		for (const f of made) {
			const blob = await read(f.path);
			if (blob) files.push({ name: f.path, data: new Uint8Array(await blob.arrayBuffer()) });
		}
		saveBlob(new Blob([zip(files)], { type: 'application/zip' }), 'files.zip');
	}

	// preview.html has a policy of its own: a srcdoc frame here would take this page's, which
	// runs no inline script
	const frame = (html: string) => (el: HTMLIFrameElement) => {
		const send = (e: MessageEvent) => {
			if (e.source === el.contentWindow && e.data === 'preview-ready') el.contentWindow?.postMessage(html, '*');
		};
		addEventListener('message', send);
		el.src = './preview.html';
		return () => removeEventListener('message', send);
	};

	// an HTML file: its code, or the page it makes
	let asPage = $state(false);
	let page = $state<{ of: string; html: string }>();
	const shown = $derived(asPage && !!file && isPage(file.path) && !file.writing && text !== undefined);
	$effect(() => {
		if (!shown) return;
		const of = file!.path;
		let gone = false;
		void buildPage(of, text!, read).then((html) => !gone && (page = { of, html }));
		return () => void (gone = true);
	});

	async function save() {
		if (!file) return;
		const name = file.path.split('/').pop()!;
		if (file.content !== undefined) saveBlob(new Blob([file.content]), name);
		else if (file.url) saveBlob(await (await call(file.url)).blob(), name);
	}
</script>

{#if open}
	<!-- svelte-ignore a11y_no_noninteractive_element_interactions, a11y_no_noninteractive_tabindex: it takes Ctrl+F -->
	<aside aria-label="Files" class="zs-panel nb-panel" onintroend={settled} onkeydown={keys} onoutroend={settled} style:--nb-wide={width ? `${width}px` : undefined} tabindex="-1" transition:slide>
		<!-- svelte-ignore a11y_no_noninteractive_element_interactions, a11y_no_noninteractive_tabindex -->
		<div aria-label="Width of the files" aria-orientation="vertical" class="nb-grip" ondblclick={() => setWidth(0)} onkeydown={nudge} onpointerdown={drag} role="separator" tabindex="0"></div>
		<div class="zs-tabs">
			<button aria-label="All files" aria-pressed={tree} class="zs-get" onclick={() => (tree = !tree)} title="All files" type="button"><FolderTree class="zs-icon" /></button>
			<div bind:this={tabs} class="zs-tablist" role="tablist">
				{#each files as f (f.path)}
					<button aria-selected={file?.path === f.path} onclick={() => panel.show(f.path)} role="tab" title={f.path} type="button">{f.path.length > 40 ? `…/${f.path.split('/').pop()}` : f.path}</button>
				{/each}
				{#if output}
					<button aria-selected={panel.active === OUTPUT} onclick={() => panel.show(OUTPUT)} role="tab" type="button">Output</button>
				{/if}
			</div>
			{#if file && isPage(file.path) && panel.active !== OUTPUT}
				<div class="nb-switch">
					<button aria-pressed={!asPage} onclick={() => (asPage = false)} type="button">Code</button>
					<button aria-pressed={asPage} onclick={() => (asPage = true)} type="button">Page</button>
				</div>
			{/if}
			<button aria-label="Copy" class="zs-get" disabled={text === undefined} onclick={() => void copyToClipboard(text!, 'Copied')} title="Copy" type="button"><Copy class="zs-icon" /></button>
			{#if file}<button aria-label="Download" class="zs-get" onclick={() => void save()} title="Download" type="button"><Download class="zs-icon" /></button>{/if}
			<button aria-label="Close files" class="zs-get" onclick={() => panel.close()} title="Close" type="button"><X class="zs-icon" /></button>
		</div>
		{#if finding}
			<div class="nb-find">
				<input aria-label="Find in the code" bind:this={box} bind:value={query} oninput={() => (hit = 0)} onkeydown={step} placeholder="Find" spellcheck="false" />
				<span aria-live="polite">{!query ? '' : found.length ? `${found.indexOf(current!) + 1} of ${found.length}` : 'not found'}</span>
				<button aria-label="Close the search" class="zs-get" onclick={() => (finding = false)} type="button"><X class="zs-icon" /></button>
			</div>
		{/if}
		<div class="nb-body">
			{#if tree}<Tree active={file?.path} all={saveAll} paths={made.map((f) => f.path)} pick={(p) => panel.show(p)} />{/if}
			<div class="zs-panel-body">
				{#if shown && page?.of === file?.path}
					<iframe class="nb-page" sandbox="allow-scripts" title="The page" {@attach frame(page!.html)}></iframe>
				{:else}
				{#if image && got?.src}
					<img alt={file!.path} class="zs-img" src={got.src} />
				{:else if text !== undefined}
					{#key file?.path ?? OUTPUT}
						<CodeView fill find={finding ? query : ''} {jump} line={22} lang={panel.active === OUTPUT ? 'output' : file?.path} live={!!file?.writing} numbers={panel.active !== OUTPUT} {text} />
					{/key}
				{:else}
					<p class="zs-label">{!file ? 'No files in this chat yet.' : (got?.error ?? (file.url ? 'Reading the file' : 'This file can only be read in the chat’s workspace.'))}</p>
				{/if}
				{/if}
			</div>
		</div>
		{#if file}
			<div class="zs-foot">
				<span class={file.writing ? 'zs-writing-note' : ''}>{file.writing ? `Writing, line ${lines}` : lines ? `${lines} ${lines === 1 ? "line" : "lines"}` : ''}</span>
				<span>{speed}</span>
			</div>
		{/if}
	</aside>
{/if}
