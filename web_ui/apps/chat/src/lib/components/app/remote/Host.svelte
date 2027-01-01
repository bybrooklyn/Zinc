<script lang="ts">
	import { isCode } from './remote.ts';
	import { Folder, LogOut, Plus, Square, Terminal } from '@lucide/svelte';
	import { onMount, tick } from 'svelte';

	interface Project { name: string; path: string; root: string }
	interface ModelOpt { id: string; label: string }
	interface Session { id: string; project: string; path: string; model: string }
	interface HostState { folders: string[]; projects: Project[]; models: ModelOpt[]; defaultModel: string; sessions: Session[] }

	let phase = $state<'checking' | 'signin' | 'ready' | 'down'>('checking');
	let code = $state('');
	let codeError = $state('');
	let signing = $state(false);
	let codeInput = $state<HTMLInputElement>();
	let state = $state<HostState | null>(null);
	let picks = $state<Record<string, string>>({});
	let newRoot = $state('');
	let newName = $state('');
	let newModel = $state('');
	let busy = $state(false);
	let actionError = $state('');

	const api = (path: string, init: RequestInit = {}) => fetch(path, { credentials: 'same-origin', ...init });
	const post = (path: string, body?: unknown) =>
		api(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: body === undefined ? undefined : JSON.stringify(body) });

	const modelLabel = (id: string) => state?.models.find((m) => m.id === id)?.label ?? id;
	const basename = (p: string) => p.split('/').filter(Boolean).pop() ?? p;

	function toSignin() {
		state = null;
		code = '';
		codeError = '';
		phase = 'signin';
		void tick().then(() => codeInput?.focus());
	}

	async function loadState() {
		try {
			const r = await api('/host-api/state');
			if (r.status === 401) return toSignin();
			if (!r.ok) throw new Error('state');
			const s = (await r.json()) as HostState;
			state = s;
			for (const p of s.projects) if (!picks[p.path]) picks[p.path] = s.defaultModel;
			if (!newRoot && s.folders.length > 0) newRoot = s.folders[0];
			if (!newModel) newModel = s.defaultModel;
			phase = 'ready';
		} catch {
			phase = 'down';
		}
	}

	async function signin(e: SubmitEvent) {
		e.preventDefault();
		if (!isCode(code)) return (codeError = 'Enter the 6 digits from your authenticator app.');
		signing = true;
		codeError = '';
		try {
			const r = await post('/host/login', { code });
			if (r.status === 401) {
				codeError = 'That code did not work. Five wrong codes lock sign-in for a while.';
				code = '';
				codeInput?.focus();
			} else if (!r.ok) codeError = 'zn host did not answer. Try again.';
			else {
				code = '';
				await loadState();
			}
		} catch {
			codeError = 'Could not reach zn host.';
		}
		signing = false;
	}

	async function apiError(r: Response): Promise<string> {
		const b = (await r.json().catch(() => null)) as { error?: string } | null;
		return b?.error ?? `zn host refused (${r.status})`;
	}

	async function openProject(p: Project) {
		if (busy) return;
		busy = true;
		actionError = '';
		try {
			const r = await post('/host-api/open', { path: p.path, model: picks[p.path] ?? state?.defaultModel ?? 'zinc' });
			if (r.status === 401) return toSignin();
			if (!r.ok) {
				actionError = await apiError(r);
				return;
			}
			const body = (await r.json()) as { url: string };
			window.location.href = body.url;
		} catch {
			actionError = 'Could not reach zn host.';
		}
		busy = false;
	}

	async function createProject(e: SubmitEvent) {
		e.preventDefault();
		if (busy || !newName.trim() || !newRoot) return;
		busy = true;
		actionError = '';
		try {
			const r = await post('/host-api/new', { root: newRoot, name: newName.trim(), model: newModel || state?.defaultModel || 'zinc' });
			if (r.status === 401) return toSignin();
			if (!r.ok) {
				actionError = await apiError(r);
				return;
			}
			const body = (await r.json()) as { url: string };
			window.location.href = body.url;
		} catch {
			actionError = 'Could not reach zn host.';
		}
		busy = false;
	}

	async function closeSession(id: string) {
		if (busy) return;
		busy = true;
		actionError = '';
		try {
			const r = await post('/host-api/close', { id });
			if (r.status === 401) return toSignin();
			if (!r.ok) actionError = await apiError(r);
			else await loadState();
		} catch {
			actionError = 'Could not reach zn host.';
		}
		busy = false;
	}

	async function signOut() {
		try {
			await post('/host/logout');
		} catch { /* going to the sign-in either way */ }
		toSignin();
	}

	onMount(() => void loadState());
</script>

<div class="host dark">
	{#if phase === 'checking'}
		<p class="quiet centre">Checking zn host…</p>
	{:else if phase === 'down'}
		<div class="centrewrap">
			<div class="signin">
				<h1>zn host did not answer</h1>
				<p>Is <code>zn host</code> running on that computer?</p>
				<button class="primary" onclick={() => void loadState()}>Try again</button>
			</div>
		</div>
	{:else if phase === 'signin'}
		<div class="centrewrap signinwrap">
			<div class="signin">
				<h1>Sign in</h1>
				<form onsubmit={signin}>
					<label for="host-code">Code</label>
					<input
						id="host-code"
						bind:this={codeInput}
						bind:value={code}
						inputmode="numeric"
						autocomplete="one-time-code"
						maxlength="6"
						placeholder="123456"
						aria-describedby="host-code-err"
					/>
					{#if codeError}<p class="errtext" id="host-code-err" role="alert">{codeError}</p>{/if}
					<button class="primary wide" disabled={signing || code.length === 0}>{signing ? 'Signing in…' : 'Sign in'}</button>
				</form>
				<p class="fine">Enter the code shown by <code>zn host</code> on that computer.</p>
			</div>
		</div>
	{:else if state}
		<header class="pt-safe-3">
			<div class="hrow">
				<div class="htitle">
					<strong>Zinc host</strong>
					<span>Chats on this computer, in its approved folders.</span>
				</div>
				<button class="signout" onclick={() => void signOut()}><LogOut size={14} /> <span>Sign out</span></button>
			</div>
		</header>

		<main>
			{#if actionError}<p class="errtext" role="alert">{actionError}</p>{/if}

			{#if state.sessions.length > 0}
				<section>
					<h2>Running chats</h2>
					{#each state.sessions as sess (sess.id)}
						<div class="row">
							<span class="rowicon"><Terminal size={16} /></span>
							<span class="rowmain">
								<strong>{sess.project}</strong>
								<span class="sub">{modelLabel(sess.model)} · {sess.path}</span>
							</span>
							<a class="primary small" href={`/s/${sess.id}/remote`}>Open chat</a>
							<button class="ghostbtn" disabled={busy} onclick={() => void closeSession(sess.id)}><Square size={13} /> End</button>
						</div>
					{/each}
				</section>
			{/if}

			<section>
				<h2>Projects</h2>
				{#if state.folders.length === 0}
					<p class="note">No folders are approved yet. On this computer, approve one in a terminal:</p>
					<p class="boxline"><code>zn host allow ~/projects</code></p>
					<p class="note">Only that computer's own command line can approve a folder.</p>
				{:else}
					{#each state.folders as root (root)}
						<div class="roothead"><Folder size={15} /> <strong>{basename(root)}</strong> <span class="sub">{root}</span></div>
						{#each state.projects.filter((p) => p.root === root) as p (p.path)}
							<div class="row">
								<span class="rowicon"><Folder size={16} /></span>
								<span class="rowmain">
									<strong>{p.name}</strong>
									<span class="sub">{p.path}</span>
								</span>
								<select aria-label={`Model for ${p.name}`} bind:value={picks[p.path]}>
									{#each state.models as m (m.id)}<option value={m.id}>{m.label}</option>{/each}
								</select>
								<button class="primary small" disabled={busy} onclick={() => void openProject(p)}>Open</button>
							</div>
						{/each}
					{/each}
				{/if}
			</section>

			{#if state.folders.length > 0}
				<section>
					<h2>New project</h2>
					<form class="newform" onsubmit={createProject}>
						<label>
							Folder
							<select bind:value={newRoot}>
								{#each state.folders as root (root)}<option value={root}>{root}</option>{/each}
							</select>
						</label>
						<label>
							Name
							<input bind:value={newName} placeholder="my-project" maxlength="80" autocomplete="off" />
						</label>
						<label>
							Model
							<select bind:value={newModel}>
								{#each state.models as m (m.id)}<option value={m.id}>{m.label}</option>{/each}
							</select>
						</label>
						<button class="primary" disabled={busy || !newName.trim()}><Plus size={15} /> New project</button>
					</form>
					<p class="note">Makes the folder inside the approved one, runs <code>git init</code> there, and opens a chat in it.</p>
				</section>
			{/if}
		</main>
	{/if}
</div>

<style>
	.host {
		--bg: #1a1816;
		--panel: #211e1b;
		--card: #2a2622;
		--box: #181513;
		--ink: #ece6dc;
		--mut: #a79f93;
		--mut2: #ada596;
		--line: #29241f;
		--accent: #e8843c;
		--accentink: #1a1816;
		--bad: #e08a76;
		background: var(--bg);
		color: var(--ink);
		font-family: Inter, 'Noto Sans', sans-serif;
		font-size: 16px;
		line-height: 1.55;
		min-height: 100dvh;
	}
	button { touch-action: manipulation; }
	.quiet { color: var(--mut); }
	.centre { text-align: center; padding: 3rem 1rem; }
	.centrewrap { min-height: 100dvh; display: grid; place-items: center; padding: 1.5rem 1rem; }
	.signin { max-width: 26rem; width: 100%; }
	.signin h1 { font-size: 20px; line-height: 1.4; color: #fff; font-weight: 600; margin-bottom: 16px; }
	.signin p { color: var(--mut); margin-bottom: 12px; }
	.signin code, .boxline code, .note code { font-family: 'JetBrains Mono', 'Noto Sans Mono', monospace; font-size: 13.5px; }
	.newform label { display: flex; gap: 7px; color: var(--mut); font-size: 14px; margin: 16px 0 8px; flex-direction: column; align-items: stretch; }
	.signin label { display: block; color: var(--mut); font-size: 14px; margin: 0 0 8px; }
	.signin input {
		width: 100%; background: var(--box); border: 1px solid #7d7468; border-radius: 4px;
		color: var(--ink); font-family: 'JetBrains Mono', 'Noto Sans Mono', monospace; font-size: 24px; letter-spacing: 0.35em;
		text-align: center; padding: 12px 8px 12px 0.35em; margin-bottom: 14px;
	}
	.signin input::placeholder { color: var(--mut); }
	.signin input:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
	.signin input:focus { box-shadow: none; border-color: var(--line, currentColor); }
	.primary { display: inline-flex; align-items: center; gap: 7px; background: var(--accent); color: var(--accentink); border: 0; border-radius: 4px; font-weight: 600; padding: 10px 20px; font-size: 16px; text-decoration: none; cursor: pointer; }
	.primary:disabled { background: #3a332c; color: var(--mut2); cursor: default; }
	.primary.small { padding: 7px 14px; font-size: 14.5px; flex: none; }
	.wide { width: 100%; justify-content: center; }
	.fine { font-size: 14px; color: var(--mut); margin-top: 12px; }
	.errtext { color: var(--bad); font-size: 14px; margin-bottom: 12px; }
	header { position: sticky; top: 0; z-index: 5; background: var(--panel); border-bottom: 1px solid var(--line); padding: 14px 20px; }
	.hrow { display: flex; align-items: center; gap: 12px; max-width: 56rem; margin: 0 auto; width: 100%; }
	.htitle { display: flex; flex-direction: column; line-height: 1.3; min-width: 0; flex: 1; }
	.htitle strong { color: #fff; font-size: 16px; }
	.htitle span { color: var(--mut2); font-size: 13px; }
	.signout { display: inline-flex; align-items: center; gap: 6px; background: transparent; border: 0; color: var(--mut); font-size: 13.5px; cursor: pointer; padding: 6px 4px; flex: none; }
	main { width: 100%; max-width: 56rem; margin: 0 auto; padding: 24px 20px 40px; display: flex; flex-direction: column; gap: 30px; }
	section h2 { font-size: 17px; color: #fff; font-weight: 600; margin-bottom: 12px; }
	.roothead { display: flex; align-items: center; gap: 7px; color: var(--mut); font-size: 14px; margin: 18px 0 8px; flex-wrap: wrap; }
	.roothead strong { color: var(--ink); }
	.sub { color: var(--mut2); font-size: 12.5px; overflow-wrap: anywhere; }
	.row { display: flex; align-items: center; gap: 10px; background: var(--panel); box-shadow: inset 0 0 0 1px var(--line); border-radius: 4px; padding: 10px 14px; margin-bottom: 8px; flex-wrap: wrap; }
	.rowicon { color: var(--accent); flex: none; display: grid; place-items: center; }
	.rowmain { display: flex; flex-direction: column; min-width: 0; flex: 1; }
	.rowmain strong { color: var(--ink); font-weight: 600; }
	select, .newform input {
		background: var(--box); color: var(--ink); border: 1px solid #7d7468; border-radius: 4px;
		font: inherit; font-size: 14px; padding: 8px 10px; max-width: 100%;
	}
	.ghostbtn { display: inline-flex; align-items: center; gap: 6px; background: transparent; border: 0; color: var(--mut); font-size: 14px; cursor: pointer; padding: 7px 10px; flex: none; }
	.ghostbtn:disabled { color: var(--mut2); cursor: default; }
	.newform { display: flex; flex-direction: column; gap: 2px; background: var(--panel); box-shadow: inset 0 0 0 1px var(--line); border-radius: 4px; padding: 6px 18px 18px; }
	.newform .primary { align-self: flex-start; margin-top: 14px; }
	.note { color: var(--mut); font-size: 14.5px; margin-top: 10px; }
	.boxline { background: var(--box); border-radius: 4px; box-shadow: inset 0 0 0 1px var(--line); padding: 12px 18px; margin-top: 10px; }
	@media (max-width: 640px) {
		.signout span { display: none; }
	}

	/* a normal sign-in, centred, in the chat page's colours and type */
	/* this page is always dark: the dark values of notebook.css */
	.signinwrap { --nb-sheet: #211e1b; --nb-field: #312c27; --nb-press: #3b352f; --nb-margin: #5a5148; --nb-text: #ece6dc; --nb-dim: #aaa195; background: var(--nb-sheet); color: var(--nb-text); font-family: var(--nb-font); }
	.signinwrap .signin { max-width: 20rem; text-align: center; }
	.signinwrap h1 { font: 500 28px/1.2 var(--nb-font); color: var(--nb-text); margin-bottom: 28px; }
	.signinwrap label { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); }
	.signinwrap input { height: 52px; margin-bottom: 12px; background: var(--nb-field); border: 1px solid var(--nb-margin); border-radius: 12px; color: var(--nb-text); font: 20px var(--nb-mono); letter-spacing: 0.3em; }
	.signinwrap input:focus, .signinwrap input:focus-visible { outline: none; box-shadow: none; border-color: var(--nb-orange); }
	.signinwrap .primary { justify-content: center; width: 100%; height: 48px; border-radius: 12px; background: var(--nb-orange); color: #1a1816; }
	.signinwrap .primary:disabled { opacity: 1; background: var(--nb-press); color: var(--nb-dim); }
	.signinwrap p { font-size: 14px; color: var(--nb-dim); margin-top: 16px; }
</style>
