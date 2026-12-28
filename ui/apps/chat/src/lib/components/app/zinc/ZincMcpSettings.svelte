<script lang="ts">
	// ZInC: GET/PUT /zinc/mcp, the MCP servers zn starts (a stdio command) or calls (an HTTP URL);
	// their tools reach the model as mcp__<server>__<tool>.
	import { Button } from '#lib/llama-ui/components/ui/button/index.ts';
	import { Input } from '#lib/llama-ui/components/ui/input/index.ts';
	import { Switch } from '#lib/llama-ui/components/ui/switch/index.ts';
	import { Textarea } from '#lib/llama-ui/components/ui/textarea/index.ts';
	import { Plus, Trash2 } from '@lucide/svelte';
	import SettingsGroup from '#lib/components/app/settings/SettingsGroup.svelte';
	import { json } from '#lib/services/zn.service.ts';
	import { onMount } from 'svelte';

	interface Server {
		name: string;
		command?: string;
		args?: string[];
		url?: string;
		env?: Record<string, string>;
		enabled: boolean;
	}
	type Row = Server & { argline: string; envlines: string };
	interface Tool {
		name: string;
		server?: string;
	}

	let rows = $state<Row[]>([]);
	let tools = $state<Tool[]>([]);
	let loaded = $state(false);

	const toRow = (s: Server): Row => ({
		...s,
		argline: (s.args ?? []).join(' '),
		envlines: Object.entries(s.env ?? {})
			.map(([k, v]) => `${k}=${v}`)
			.join('\n')
	});
	function fromRow({ argline, envlines, ...s }: Row): Server {
		const env = Object.fromEntries(
			envlines
				.split('\n')
				.filter((l) => l.includes('='))
				.map((l) => [l.slice(0, l.indexOf('=')).trim(), l.slice(l.indexOf('=') + 1)])
		);
		// untouched arguments keep their spaces; what this page does not show (headers, cwd) stays
		const typed = argline.trim() ? argline.trim().split(/\s+/) : [];
		const args = argline === (s.args ?? []).join(' ') ? s.args : typed;
		return s.url
			? { ...s, args: undefined, command: undefined, env }
			: { ...s, args, env, url: undefined };
	}
	const loadTools = async () => (tools = await json<Tool[]>('/zinc/mcp/tools').catch(() => []));
	const toolsOf = (name: string) =>
		tools.filter((t) => t.server === name || t.name.startsWith(`mcp__${name}__`));

	let said = $state('');

	onMount(async () => {
		try {
			rows = (await json<{ servers: Server[] }>('/zinc/mcp')).servers.map(toRow);
			await loadTools();
		} catch (e) {
			said = (e as Error).message;
		}
		loaded = true;
	});

	async function save() {
		said = '';
		try {
			await json('/zinc/mcp', 'PUT', { servers: $state.snapshot(rows).map(fromRow) });
			said = 'Saved.';
			await loadTools();
		} catch (e) {
			said = (e as Error).message;
		}
	}
</script>

<SettingsGroup sub title="MCP servers">
	{#each rows as r, i (i)}
		{@const own = toolsOf(r.name)}
		<div class="space-y-3 rounded-xl border border-border/60 p-4">
			<div class="flex items-center gap-3">
				<Input bind:value={r.name} class="flex-1" placeholder="Name" />
				<Switch bind:checked={r.enabled} aria-label="Enabled" size="md" />
				<Button aria-label="Remove {r.name}" onclick={() => rows.splice(i, 1)} size="icon" variant="ghost">
					<Trash2 class="size-icon-md" />
				</Button>
			</div>
			<Input bind:value={r.url} placeholder="HTTP URL, or leave empty and give a command" />
			{#if !r.url}
				<div class="flex gap-2">
					<Input bind:value={r.command} class="w-1/3" placeholder="Command" />
					<Input bind:value={r.argline} class="flex-1" placeholder="Arguments" />
				</div>
			{/if}
			<Textarea bind:value={r.envlines} class="min-h-14 font-mono text-caption" placeholder="KEY=value, one per line" />
			{#if own.length}
				<p class="text-caption text-muted-foreground">
					{own.length} tools: {own.map((t) => t.name.replace(`mcp__${r.name}__`, '')).join(', ')}
				</p>
			{/if}
		</div>
	{:else}
		{#if loaded}<p class="text-body-sm text-muted-foreground">No MCP servers yet.</p>{/if}
	{/each}

	<div class="flex flex-wrap justify-between gap-2">
		<Button onclick={() => rows.push(toRow({ command: '', enabled: true, name: '' }))} variant="outline">
			<Plus class="size-icon-md" /> Add server
		</Button>
		<Button onclick={save}>Save</Button>
	</div>
	<p class="text-body-sm text-muted-foreground" role="status">{said}</p>
</SettingsGroup>
