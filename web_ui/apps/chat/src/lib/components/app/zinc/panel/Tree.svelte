<script lang="ts">
	// What the chat made, as folders, and all of it as one zip.
	import { Download } from '@lucide/svelte';
	import { treeRows } from './tree.ts';

	let { paths, active, pick, all }: { paths: string[]; active?: string; pick: (path: string) => void; all: () => Promise<void> } = $props();
	const rows = $derived(treeRows(paths));
	let packing = $state(false);
	async function download() {
		packing = true;
		await all().finally(() => (packing = false));
	}
</script>

<nav aria-label="All files" class="nb-tree">
	<ul>
		{#each rows as row (row.path ?? `${row.depth}/${row.name}/`)}
			<li style:padding-left="{row.depth * 14}px">
				{#if row.path}
					<button aria-current={row.path === active} onclick={() => pick(row.path!)} title={row.path} type="button">{row.name}</button>
				{:else}
					<span>{row.name}/</span>
				{/if}
			</li>
		{/each}
	</ul>
	<button class="nb-all" disabled={packing || !paths.length} onclick={() => void download()} type="button"><Download class="zs-icon" />Download all</button>
</nav>
