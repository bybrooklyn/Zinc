<script lang="ts">
	// A change: removed lines red with −, added green with +, unchanged stretches folded.
	import { SvelteSet } from 'svelte/reactivity';
	import { foldContext, parseDiff, type DiffRow } from './diff.ts';
	import { languageOf, load, tokens } from './highlight.ts';

	let { diff, path }: { diff: string; path: string } = $props();

	const open = new SvelteSet<number>();
	const language = $derived(languageOf(path));
	let ready = $state('');
	$effect(() => {
		const l = language;
		if (l) void load(l).then(() => (ready = l));
	});
	const rows = $derived(
		foldContext(parseDiff(diff)).flatMap((r, i): (DiffRow | { type: 'button'; i: number; n: number })[] =>
			r.type !== 'fold' ? [r] : open.has(i) ? r.rows : [{ type: 'button', i, n: r.rows.length }]
		)
	);
	const draw = (text: string) => (language && ready === language ? (tokens(text, language)[0] ?? []) : [{ text }]);
</script>

<div class="zs-code">
	<div class="zs-scroll">
		<div class="zs-diff">
			{#each rows as r, k (k)}
				{#if r.type === 'button'}
					<button class="zs-more" onclick={() => open.add(r.i)} type="button">{r.n} unchanged lines</button>
				{:else if r.type === 'gap'}
					<div class="zs-gap">{r.text}</div>
				{:else if r.type !== 'fold'}
					<div class={['zs-row', r.type === 'add' && 'zs-add', r.type === 'del' && 'zs-del']}>
						<span class="zs-num" aria-hidden="true">{r.new ?? r.old}</span><span class="zs-sign">{r.type === 'add' ? '+' : r.type === 'del' ? '−' : ' '}</span><code
							>{#each draw(r.text) as t, i (i)}<span class={'cls' in t ? t.cls : undefined}>{t.text}</span>{/each}</code
						>
					</div>
				{/if}
			{/each}
		</div>
	</div>
</div>
