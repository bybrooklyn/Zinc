<script lang="ts">
	// The files a reply made: click to open beside (or over) the chat.
	import { Download, FileText } from '@lucide/svelte';
	import { download } from '#lib/services/zn.service.ts';
	import { conversationsStore } from '#lib/stores/index.ts';
	import type { ToolStep } from '#lib/types/index.ts';
	import { panel } from '../panel/panel.svelte.ts';
	import { filesOf } from './files.ts';
	import { notices } from '#lib/components/app/notebook/notices.svelte.ts';

	let { steps }: { steps: ToolStep[] } = $props();
	const conv = $derived(conversationsStore.activeConversation?.id ?? '');
	const files = $derived(filesOf(steps, conversationsStore.mode === 'full' ? conv : undefined));
	const image = (p: string) => /\.(png|jpe?g|gif|webp)$/i.test(p);
</script>

{#if files.length}
	<ul class="zs-files">
		{#each files as f (f.path)}
			<li>
				<button class="zs-file" onclick={() => panel.open(conv, f.path)} type="button"><FileText aria-hidden="true" class="zs-icon" />{f.path}</button>
				{#if f.url}
					<button aria-label="Download {f.path}" class="zs-get" onclick={() => void download(f.url!, f.path.split('/').pop()!).catch(() => notices.say({ text: 'That file isn’t there any more.' }))} title="Download" type="button"
						><Download aria-hidden="true" class="zs-icon" /></button
					>
				{/if}
				{#if image(f.path) && f.url}<img alt={f.path} class="zs-img" src={`.${f.url}`} />{/if}
			</li>
		{/each}
	</ul>
{/if}
