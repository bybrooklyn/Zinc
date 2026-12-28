<script lang="ts">
	// Code with line numbers, drawn as far as it is seen: thousands of lines cost a screenful.
	import { Lines } from './lines.ts';
	import { languageOf, load, tokens } from './highlight.ts';
	import type { Token } from './tokens.ts';
	import { outputTokens } from './out.ts';

	interface Props {
		text: string;
		/** a path or a language name */
		lang?: string;
		/** still being written: follow its end */
		live?: boolean;
		numbers?: boolean;
		/** lines shown until "show all" */
		fold?: number;
		/** fill the height given instead of the usual box */
		fill?: boolean;
		/** first line's number */
		/** a line's height in px */
		line?: number;
		start?: number;
		/** words to mark, and the line (from 0) to bring into view */
		find?: string;
		jump?: { line: number };
		/** a note that stands in the line of "Show all" */
		after?: string;
	}
	let { text, lang = '', live = false, numbers = true, fold, fill = false, start = 1, line = 20, find = '', jump, after }: Props = $props();

	const LINE = $derived(line);
	const CHUNK = 100;
	const doc = new Lines();
	// while it is written, the empty line the cursor stands on counts
	const view = $derived.by(() => {
		const n = doc.sync(text);
		return { n: live && text.endsWith('\n') ? doc.lines.length : n, length: text.length };
	});
	const output = $derived(lang === 'output');
	const language = $derived(output ? undefined : languageOf(lang));
	let ready = $state('');
	$effect(() => {
		const l = language;
		if (l) void load(l).then(() => (ready = l));
	});

	let showAll = $state(false);
	const folded = $derived(!live && !fill && !showAll && fold !== undefined && view.n > fold + 2);

	let box = $state<HTMLDivElement>();
	let top = $state(0);
	let height = $state(400);
	let follow = true;

	const first = $derived(folded ? 0 : Math.max(0, Math.floor(top / LINE) - 20));
	const last = $derived(folded ? fold! : Math.min(view.n, Math.ceil((top + height) / LINE) + 20));

	const cache = new Map<number, { src: string; lang: string; lines: Token[][] }>();
	function chunk(i: number): Token[][] {
		const src = doc.lines.slice(i * CHUNK, (i + 1) * CHUNK).join('\n');
		const l = output ? 'output' : ready === language ? (language ?? '') : '';
		let c = cache.get(i);
		if (!c || c.src !== src || c.lang !== l) {
			c = { src, lang: l, lines: output ? outputTokens(src.split('\n')) : l ? tokens(src, l) : src.split('\n').map((t) => [{ text: t }]) };
			cache.set(i, c);
		}
		return c.lines;
	}
	const rows = $derived.by(() => {
		void view.length;
		const out: { n: number; tokens: Token[] }[] = [];
		let at = -1;
		let lines: Token[][] = [];
		for (let i = first; i < last; i++) {
			const c = Math.floor(i / CHUNK);
			if (c !== at) lines = chunk((at = c));
			out.push({ n: i, tokens: lines[i % CHUNK] ?? [] });
		}
		return out;
	});

	// once the text reaches that far (it may still be on its way)
	const reached = $derived(jump !== undefined && view.n > jump.line);
	$effect(() => {
		if (!jump || !reached || !box) return;
		follow = false;
		box.scrollTop = Math.max(0, jump.line * LINE - box.clientHeight / 3);
		top = box.scrollTop;
	});
	// marked over the text as it is drawn: nothing in the page is changed for it
	$effect(() => {
		void rows;
		const q = find.toLowerCase();
		if (!q || !box || !('highlights' in CSS)) return;
		const marks = new Highlight();
		for (const code of box.querySelectorAll('.zs-row code')) {
			const walk = document.createTreeWalker(code, NodeFilter.SHOW_TEXT);
			const nodes: [Node, number][] = [];
			let all = '';
			for (let n = walk.nextNode(); n; n = walk.nextNode()) {
				nodes.push([n, all.length]);
				all += n.textContent;
			}
			const at = (i: number) => nodes.findLast(([, from]) => from <= i)!;
			for (let i = all.toLowerCase().indexOf(q); i >= 0; i = all.toLowerCase().indexOf(q, i + q.length)) {
				const [a, from] = at(i);
				const [b, to] = at(i + q.length - 1);
				const range = new Range();
				range.setStart(a, i - from);
				range.setEnd(b, i + q.length - to);
				marks.add(range);
			}
		}
		CSS.highlights.set('nb-find', marks);
		return () => void CSS.highlights.delete('nb-find');
	});

	function onscroll() {
		if (!box) return;
		top = box.scrollTop;
		follow = box.scrollHeight - box.clientHeight - box.scrollTop < LINE * 1.5;
	}
	$effect(() => {
		void view.length;
		if (!live || !box || !follow) return;
		const frame = requestAnimationFrame(() => {
			if (box && follow) {
				box.scrollTop = box.scrollHeight;
				top = box.scrollTop;
			}
		});
		return () => cancelAnimationFrame(frame);
	});
</script>

<div class={['zs-code', fill && 'zs-fill', live && 'zs-live', !numbers && 'zs-plain', !folded && top > 0 && 'zs-above']}>
	<!-- svelte-ignore a11y_no_noninteractive_tabindex: a scrolling region must be reachable by keyboard -->
	<div bind:this={box} bind:clientHeight={height} class="zs-scroll" {onscroll} role="region" aria-label="Code" tabindex="0">
		<div class="zs-sheet" style:height="{(folded ? fold! : view.n) * LINE}px" style:min-width="{doc.longest + (numbers ? 8 : 2)}ch">
			<div style:transform="translateY({first * LINE}px)">
				{#each rows as row (row.n)}
					<div class="zs-row">
						{#if numbers}<span class="zs-num" aria-hidden="true">{start + row.n}</span>{/if}<code
							>{#each row.tokens as t, i (i)}<span class={t.cls}>{t.text}</span>{/each}{#if live && row.n === view.n - 1}<span class="zs-caret" aria-hidden="true"></span>{/if}</code
						>
					</div>
				{/each}
			</div>
		</div>
	</div>
	{#if folded}
		<div class="zs-foot-row">
			<button class="zs-more" onclick={() => (showAll = true)} type="button">Show all {view.n} lines</button>
			{#if after}<span class="zs-after">{after}</span>{/if}
		</div>
	{:else if after}
		<div class="zs-after">{after}</div>
	{/if}
</div>
