<script lang="ts">
	import MarkdownContent from '#lib/components/app/content/MarkdownContent/MarkdownContent.svelte';
	import DictateButton from '#lib/components/app/zinc/DictateButton.svelte';
	import { appendDictated } from '#lib/components/app/zinc/dictate.ts';
	import {
		answersFor,
		applyEvent,
		argsHint,
		isCode,
		msText,
		remoteBase,
		replay,
		type Item,
		type Pick,
		type RemoteState,
		type Snapshot,
		type Standing
	} from './remote.ts';
	import { ArrowUp, Check, Folder, GitBranch, Key, LogOut, Square, Terminal, X } from '@lucide/svelte';
	import { onDestroy, onMount, tick } from 'svelte';

	// /remote (a terminal chat of its own) or a `zn host` chat at /s/<id>/remote: the
	// API lives under this page's own prefix either way (host_srv passes it through).
	// Set in onMount, not at init: the build prerenders without a window.
	let base = '/remote';
	let hosted = false;

	let phase = $state<'checking' | 'signin' | 'live' | 'down'>('checking');
	let code = $state('');
	let codeError = $state('');
	let signing = $state(false);
	let codeInput = $state<HTMLInputElement>();
	let items = $state<Item[]>([]);
	let busy = $state(false);
	let standing = $state<Standing | null>(null);
	let project = $state('');
	let branch = $state('');
	let connected = $state(false);
	let draft = $state('');
	let dictateNote = $state('');
	let sending = $state(false);
	let sendError = $state('');
	let picks = $state<Pick[]>([]);
	let answering = $state(false);
	let answerError = $state('');
	let atBottom = $state(true);
	let lastSeq = 0;
	let lastGen = -1;
	let source: EventSource | null = null;
	let poll: ReturnType<typeof setInterval> | undefined;

	let answers = $derived(standing ? answersFor(standing.questions, picks) : null);
	let working = $derived.by(() => {
		if (busy) return true;
		for (let i = items.length - 1; i >= 0; i--) {
			const it = items[i];
			if (it.kind === 'assistant') return !it.done;
		}
		return false;
	});

	const api = (path: string, init: RequestInit = {}) => fetch(path, { credentials: 'same-origin', ...init });
	const post = (path: string, body?: unknown) =>
		api(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: body === undefined ? undefined : JSON.stringify(body) });

	function applyState(s: RemoteState) {
		busy = s.busy;
		project = s.project ?? '';
		branch = s.branch ?? '';
		standing = s.standing;
		if (s.standing && s.standing.gen !== lastGen) {
			lastGen = s.standing.gen;
			picks = s.standing.questions.map(() => ({ choices: [], typed: '', blank: false }));
			answerError = '';
		}
		if (!s.standing) lastGen = -1;
	}

	async function stickScroll() {
		if (!atBottom) return;
		await tick();
		window.scrollTo({ top: document.documentElement.scrollHeight });
	}

	async function loadSnapshot(): Promise<boolean> {
		const r = await api(`${base}/snapshot`);
		if (r.status === 401) return false;
		if (!r.ok) throw new Error('snapshot');
		const snap = (await r.json()) as Snapshot;
		items = replay(snap.events);
		lastSeq = snap.seq;
		applyState(snap);
		return true;
	}

	function closeSource() {
		source?.close();
		source = null;
		connected = false;
	}

	function connect() {
		closeSource();
		const es = new EventSource(`${base}/events?after=${lastSeq}`, { withCredentials: true });
		source = es;
		es.onopen = () => (connected = true);
		es.onerror = () => (connected = false);
		es.onmessage = (m) => {
			const seq = Number(m.lastEventId);
			if (seq > 0 && seq <= lastSeq) return; // a reconnect replays from the old place: already drawn
			if (seq > 0) lastSeq = seq;
			let ev: Record<string, unknown>;
			try {
				ev = JSON.parse(m.data) as Record<string, unknown>;
			} catch {
				return;
			}
			if (ev.type === 'zinc.missed') {
				void (async () => {
					try {
						if (await loadSnapshot()) connect();
						else toSignin();
					} catch {
						connected = false; // the poll keeps the state honest; a reload re-reads the snapshot
					}
				})();
				return;
			}
			applyEvent(items, ev);
			void stickScroll();
		};
	}

	function startPoll() {
		stopPoll();
		poll = setInterval(() => {
			if (document.hidden || phase !== 'live') return;
			void (async () => {
				try {
					const r = await api(`${base}/state`);
					if (r.status === 401) return toSignin();
					if (r.ok) applyState((await r.json()) as RemoteState);
				} catch { /* the event stream says more; the next poll tries again */ }
			})();
		}, 4000);
	}
	function stopPoll() {
		if (poll) clearInterval(poll);
		poll = undefined;
	}

	function toSignin() {
		closeSource();
		stopPoll();
		items = [];
		standing = null;
		busy = false;
		code = '';
		codeError = '';
		phase = 'signin';
		void tick().then(() => codeInput?.focus());
	}

	async function enterLive() {
		if (!(await loadSnapshot())) return toSignin();
		phase = 'live';
		connect();
		startPoll();
		await stickScroll();
	}

	async function checkSession() {
		phase = 'checking';
		try {
			const r = await api(`${base}/state`);
			if (r.status === 401) return toSignin();
			if (!r.ok) throw new Error('state');
			applyState((await r.json()) as RemoteState);
			await enterLive();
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
			const r = await post(`${base}/login`, { code });
			if (r.status === 401) {
				codeError = 'That code did not work. Open the authenticator app’s Zinc code and try again. Five wrong codes lock sign-in for a while.';
				code = '';
				codeInput?.focus();
			} else if (!r.ok) codeError = 'The terminal chat did not answer. Try again.';
			else {
				code = '';
				await enterLive();
			}
		} catch {
			codeError = 'Could not reach the terminal chat. Is this page still open in its terminal?';
		}
		signing = false;
	}

	async function send(e?: SubmitEvent) {
		e?.preventDefault();
		const text = draft;
		if (!text.trim() || sending || standing) return;
		sending = true;
		sendError = '';
		try {
			const r = await post(`${base}/message`, { text });
			if (r.status === 401) return toSignin();
			if (!r.ok) {
				const b = (await r.json().catch(() => null)) as { message?: string; error?: string } | null;
				sendError = b?.message ?? b?.error ?? 'The terminal chat refused that message.';
				return;
			}
			draft = '';
			const ta = document.getElementById('remote-draft') as HTMLTextAreaElement | null;
			if (ta) ta.style.height = 'auto';
			atBottom = true;
			await stickScroll();
		} catch {
			sendError = 'Could not reach the terminal chat.';
		}
		sending = false;
	}

	async function stopChat() {
		try {
			const r = await post(`${base}/stop`);
			if (r.status === 401) toSignin();
		} catch { /* the poll and the stream take it from here */ }
	}

	const pickOf = (qi: number): Pick => picks[qi] ?? { choices: [], typed: '', blank: false };
	const picked = (qi: number, ci: number) => pickOf(qi).choices.includes(ci);
	function choose(qi: number, ci: number) {
		const p = { ...pickOf(qi) };
		if (standing?.questions[qi].many) p.choices = p.choices.includes(ci) ? p.choices.filter((c) => c !== ci) : [...p.choices, ci];
		else {
			p.choices = [ci];
			p.typed = '';
			p.blank = false;
		}
		picks[qi] = p;
	}

	async function sendAnswers() {
		if (!standing || !answers || answering) return;
		answering = true;
		answerError = '';
		try {
			const r = await post(`${base}/answer`, { gen: standing.gen, answers });
			if (r.status === 401) return toSignin();
			if (r.status === 409) answerError = 'That question is no longer standing. The page has re-read the terminal chat.';
			else if (!r.ok) answerError = 'The terminal chat did not take that answer.';
			const s = await api(`${base}/state`);
			if (s.ok) applyState((await s.json()) as RemoteState);
		} catch {
			answerError = 'Could not reach the terminal chat.';
		}
		answering = false;
	}

	async function signOutAll() {
		try {
			await post(`${base}/logout`);
		} catch { /* going to the sign-in either way */ }
		toSignin();
	}

	const diffClass = (l: string) => (l.startsWith('+') && !l.startsWith('+++') ? 'add' : l.startsWith('-') && !l.startsWith('---') ? 'del' : '');
	const onScroll = () => {
		atBottom = window.innerHeight + window.scrollY > document.documentElement.scrollHeight - 160;
	};

	onMount(() => {
		base = remoteBase(window.location.pathname);
		hosted = base !== '/remote';
		window.addEventListener('scroll', onScroll, { passive: true });
		void checkSession();
	});
	onDestroy(() => {
		window.removeEventListener('scroll', onScroll);
		closeSource();
		stopPoll();
	});
</script>

<div class="remote dark">
	{#if phase === 'checking'}
		<p class="quiet centre">Checking this terminal session…</p>
	{:else if phase === 'down'}
		<div class="centrewrap">
			<div class="signin">
				<h1>The terminal chat did not answer</h1>
				{#if hosted}
					<p>The chat may have ended. Open the host page to start another.</p>
				{:else}
					<p>Is <code>/remote</code> still on in its terminal?</p>
			{/if}
				<button class="primary" onclick={() => void checkSession()}>Try again</button>
			</div>
		</div>
	{:else if phase === 'signin'}
		<div class="centrewrap signinwrap">
			<div class="signin">
				<h1>Sign in</h1>
				<form onsubmit={signin}>
					<label for="remote-code">Code</label>
					<input
						id="remote-code"
						bind:this={codeInput}
						bind:value={code}
						inputmode="numeric"
						autocomplete="one-time-code"
						maxlength="6"
						placeholder="123456"
						aria-describedby="remote-code-err"
					/>
					{#if codeError}<p class="errtext" id="remote-code-err" role="alert">{codeError}</p>{/if}
					<button class="primary wide" disabled={signing || code.length === 0}>{signing ? 'Signing in…' : 'Sign in'}</button>
				</form>
				{#if hosted}
					<p class="fine">Enter the code from <code>zn host</code> on that computer.</p>
				{:else}
					<p class="fine">Enter the code from <code>/remote</code> in the terminal.</p>
				{/if}
			</div>
		</div>
	{:else}
		<header class="pt-safe-3">
			<div class="hrow">
				<div class="htitle">
					<strong>Terminal session</strong>
					<span>{hosted ? 'This chat runs on this computer, started by zn host.' : 'This page steers the chat running in a terminal.'}</span>
				</div>
			</div>
			<div class="chips">
				{#if project}<span class="chip"><Folder size={14} /> {project}</span>{/if}
				{#if branch}<span class="chip"><GitBranch size={14} /> branch {branch}</span>{/if}
				<span class="chip" data-live={connected}><span class="dot"></span>{connected ? 'Live' : 'Reconnecting'}</span>
				<button class="signout" onclick={() => void signOutAll()}><LogOut size={14} /> <span>Sign out all screens</span></button>
			</div>
		</header>

		<main>
			{#each items as item, i (i)}
				{#if item.kind === 'user'}
					<div class="bub"><span>{item.text}</span></div>
				{:else if item.kind === 'note'}
					<p class="note" class:err={item.error}>{#if item.error}<strong>Error: </strong>{/if}{item.text}</p>
				{:else if item.kind === 'assistant'}
					<div class="assistant">
						{#each item.blocks as block, bi (bi)}
							{#if block.kind === 'thinking'}
								<details class="thinking">
									<summary>Thinking</summary>
									<p>{block.text}</p>
								</details>
							{:else if block.kind === 'text'}
								{#if block.text}<MarkdownContent content={block.text} />{/if}
							{:else}
								<p class="step">
									<Terminal size={14} />
									<span><span class="mono">{block.name || 'tool'}</span>{#if argsHint(block.args)} · {argsHint(block.args)}{/if}</span>
									<span class="stateword">called</span>
								</p>
							{/if}
						{/each}
						{#if !item.done}<p class="note live-note">Working…</p>{/if}
					</div>
				{:else if item.kind === 'step'}
					<div class="stepwrap">
						<p class="step">
							{#if item.state === 'ok'}<Check size={15} class="okic" />
							{:else if item.state === 'fail'}<X size={15} class="badic" />
							{:else}<span class="livedot"></span>{/if}
							<span>{item.text}</span>
							<span class="stateword">{item.state === 'live' ? 'running' : item.state === 'ok' ? 'worked' : 'did not work'}{#if msText(item.ms)} · {msText(item.ms)}{/if}</span>
						</p>
						{#if item.show}
							<details class="boxdetails">
								<summary>Output</summary>
								<div class="box"><pre>{#each item.show.split('\n') as l, li (li)}<span class={diffClass(l)}>{l}</span>{'\n'}{/each}</pre></div>
							</details>
						{/if}
					</div>
				{:else if item.kind === 'diff'}
					<div class="box">
						<p class="boxhead">{item.what}</p>
						<pre>{#each item.diff.split('\n') as l, li (li)}<span class={diffClass(l)}>{l}</span>{'\n'}{/each}</pre>
					</div>
				{:else if item.kind === 'ask'}
					<p class="askline">
						<span class="askchip"><Key size={13} /> {item.label}</span>
						<span>{item.text}</span>
						{#if item.answered}<span class="answered">answered: {item.answered}</span>{/if}
					</p>
				{:else if item.kind === 'stopped'}
					<p class="note"><Square size={13} /> Stopped.</p>
				{/if}
			{/each}
			{#if items.length === 0}<p class="quiet centre">Nothing here yet. Write below to start this terminal chat.</p>{/if}
		</main>

		<div class="dock pb-safe-4">
			{#if standing}
				<section class="panel" aria-label="Question from the terminal chat">
					<p class="panelkind">{standing.questions.length > 1 ? 'Questions from the terminal chat' : 'Question from the terminal chat'}: answer here or in the terminal</p>
					{#each standing.questions as q, qi (qi)}
						<div class="q">
							{#if q.head}<p class="qhead">{q.head}</p>{/if}
							<h2>{q.text}</h2>
							{#if q.note}<p class="qnote">{q.note}</p>{/if}
							{#if q.also}<p class="qnote">{q.also}</p>{/if}
							{#if q.block}<pre class="qblock">{q.block}</pre>{/if}
							<div class="choices">
								{#each q.choices as c, ci (ci)}
									<button
										type="button"
										class="choice"
										data-picked={picked(qi, ci)}
										aria-pressed={picked(qi, ci)}
										onclick={() => choose(qi, ci)}
									>
										<span class="cmark">{q.many ? (picked(qi, ci) ? '[x]' : '[ ]') : `${ci + 1}.`}</span>
										<span class="clabel">{c.label}{#if c.first}<span class="rec">recommended</span>{/if}</span>
										{#if c.note}<span class="cnote">{c.note}</span>{/if}
									</button>
								{/each}
								{#if q.other}
									<div class="other">
										<label for={`remote-other-${qi}`}>{q.other}</label>
										<input
											id={`remote-other-${qi}`}
											type={q.secret ? 'password' : 'text'}
											value={pickOf(qi).typed}
											placeholder={q.other}
											oninput={(e) => (picks[qi] = { ...pickOf(qi), typed: e.currentTarget.value })}
										/>
									</div>
								{/if}
								{#if q.blank}
									<button type="button" class="choice blank" data-picked={pickOf(qi).blank} aria-pressed={pickOf(qi).blank} onclick={() => (picks[qi] = { ...pickOf(qi), blank: !pickOf(qi).blank })}>
										<span class="cmark">{pickOf(qi).blank ? '[x]' : '[ ]'}</span>
										<span class="clabel">Answer with nothing (blank)</span>
									</button>
								{/if}
							</div>
						</div>
					{/each}
					{#if answerError}<p class="errtext" role="alert">{answerError}</p>{/if}
					<button type="button" class="primary wide" disabled={!answers || answering} onclick={() => void sendAnswers()}>
						{answering ? 'Sending…' : 'Send answers'}
					</button>
					<p class="fine">{answers ? 'Every question has an answer.' : 'Choose or type an answer for each question, then send.'}</p>
				</section>
			{/if}

			<form class="composerwrap" onsubmit={send}>
				{#if sendError}<p class="errtext" role="alert">{sendError}</p>{/if}
				{#if dictateNote}<p class="errtext" role="status">{dictateNote}</p>{/if}
				<div class="composer">
					<textarea
						id="remote-draft"
						bind:value={draft}
						rows="1"
						disabled={!!standing}
						placeholder={standing ? 'Answer the question above first' : working ? 'Write your next message' : 'Write a message to the terminal chat'}
						aria-label="Message to the terminal chat"
						onkeydown={(e) => {
							if (e.key === 'Enter' && !e.shiftKey) {
								e.preventDefault();
								void send();
							}
						}}
						oninput={(e) => {
							const ta = e.currentTarget;
							ta.style.height = 'auto';
							ta.style.height = `${Math.min(ta.scrollHeight, 160)}px`;
						}}
					></textarea>
					<DictateButton
						url={`${base}/transcribe`}
						disabled={!!standing || sending}
						onText={(t) =>
							void (async () => {
								draft = appendDictated(draft, t);
								await tick();
								const ta = document.getElementById('remote-draft') as HTMLTextAreaElement | null;
								if (ta) {
									ta.style.height = 'auto';
									ta.style.height = `${Math.min(ta.scrollHeight, 160)}px`;
									ta.focus();
								}
							})()}
						onNote={(n) => (dictateNote = n)}
					/>
					{#if working}
						<button type="button" class="stopbtn" onclick={() => void stopChat()}><Square size={15} /> Stop</button>
					{/if}
					<button type="submit" class="sendbtn" disabled={!draft.trim() || sending || !!standing} aria-label="Send message"><ArrowUp size={19} /></button>
				</div>
				<p class="hint">Enter sends, Shift + Enter adds a line. A message sent while it works steers the running chat.</p>
			</form>
		</div>
	{/if}
</div>

<style>
	.remote {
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
		--ok: #8fae78;
		--bad: #e08a76;
		--live: #ee9a55;
		background: var(--bg);
		color: var(--ink);
		font-family: Inter, 'Noto Sans', sans-serif;
		font-size: 16px;
		line-height: 1.55;
		min-height: 100dvh;
		display: flex;
		flex-direction: column;
	}
	button { touch-action: manipulation; }
	.mono { font-family: 'JetBrains Mono', 'Noto Sans Mono', monospace; font-size: 13.5px; }
	.quiet { color: var(--mut); }
	.centre { text-align: center; padding: 3rem 1rem; }
	.centrewrap { flex: 1; display: grid; place-items: center; padding: 1.5rem 1rem; }
	.signin { max-width: 26rem; width: 100%; }
	.signin h1 { font-size: 20px; line-height: 1.4; color: #fff; font-weight: 600; margin-bottom: 16px; }
	.signin p { color: var(--mut); margin-bottom: 12px; }
	.signin code, .qblock, .box pre { font-family: 'JetBrains Mono', 'Noto Sans Mono', monospace; font-size: 13.5px; }
	.signin label { display: block; color: var(--mut); font-size: 14px; margin: 0 0 8px; }
	.signin input {
		width: 100%; background: var(--box); border: 1px solid #7d7468; border-radius: 4px;
		color: #fff; font-family: 'JetBrains Mono', 'Noto Sans Mono', monospace; font-size: 24px; letter-spacing: 0.35em;
		text-align: center; padding: 12px 8px 12px 0.35em; margin-bottom: 14px;
	}
	.signin input::placeholder { color: var(--mut); }
	.signin input:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
	.signin input:focus { box-shadow: none; border-color: var(--line, currentColor); }
	.primary {
		background: var(--accent); color: var(--accentink); border: 0; border-radius: 4px; font-weight: 600;
		padding: 10px 20px; font-size: 16px; cursor: pointer;
	}
	.primary:disabled { background: #3a332c; color: var(--mut2); cursor: default; }
	.wide { width: 100%; padding: 12px 20px; }
	.fine { font-size: 14px; color: var(--mut); margin-top: 12px; }
	.errtext { color: var(--bad); font-size: 14px; margin-bottom: 12px; }

	header {
		position: sticky; top: 0; z-index: 5; background: var(--panel);
		border-bottom: 1px solid var(--line); padding-left: 20px; padding-right: 20px; padding-bottom: 12px;
	}
	.hrow { display: flex; align-items: center; gap: 12px; max-width: 56rem; margin: 0 auto; width: 100%; }
	.htitle { display: flex; flex-direction: column; line-height: 1.3; min-width: 0; }
	.htitle strong { color: #fff; font-size: 16px; }
	.htitle span { color: var(--mut2); font-size: 13px; }
	.chips { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; max-width: 56rem; margin: 10px auto 0; width: 100%; }
	.chip {
		display: inline-flex; align-items: center; gap: 6px; background: var(--card); color: var(--ink);
		border-radius: 4px; padding: 4px 12px; font-size: 13.5px; box-shadow: inset 0 0 0 1px var(--line);
	}
	.chip .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--mut2); }
	.chip[data-live='true'] .dot { background: var(--ok); }
	.signout {
		margin-left: auto; display: inline-flex; align-items: center; gap: 6px; background: transparent; border: 0;
		color: var(--mut); font-size: 13.5px; cursor: pointer; padding: 6px 4px;
	}

	main { flex: 1; width: 100%; max-width: 56rem; margin: 0 auto; padding: 24px 20px 32px; display: flex; flex-direction: column; gap: 18px; }
	.bub { display: flex; justify-content: flex-end; }
	.bub span {
		background: #362c23; color: var(--ink); border-radius: 6px; padding: 10px 18px;
		max-width: 70%; line-height: 1.5; white-space: pre-wrap; overflow-wrap: anywhere;
	}
	.note { color: var(--mut); font-size: 14.5px; display: flex; gap: 7px; align-items: baseline; }
	.note.err { color: var(--bad); }
	.live-note { color: var(--live); }
	.assistant { display: flex; flex-direction: column; gap: 12px; min-width: 0; }
	.thinking { color: var(--mut); font-size: 14.5px; }
	.thinking summary { cursor: pointer; color: var(--mut2); }
	.thinking p { white-space: pre-wrap; padding: 8px 0 0 14px; margin-top: 8px; }
	.step { display: flex; align-items: center; gap: 9px; color: var(--mut); font-size: 14.5px; flex-wrap: wrap; }
	.stepwrap { display: flex; flex-direction: column; gap: 8px; }
	.stateword { color: var(--mut2); font-size: 13px; }
	:global(.okic) { color: var(--ok); flex: none; }
	:global(.badic) { color: var(--bad); flex: none; }
	.livedot { width: 9px; height: 9px; border-radius: 50%; background: var(--live); flex: none; }
	.boxdetails summary { cursor: pointer; color: var(--mut2); font-size: 13.5px; }
	.box { background: var(--box); border-radius: 4px; box-shadow: inset 0 0 0 1px var(--line); overflow: hidden; }
	.boxhead { padding: 11px 18px; font-size: 14px; color: var(--mut); border-bottom: 1px solid #231f1b; }
	.box pre, .qblock {
		padding: 12px 18px; color: #cfc7ba; line-height: 22px; overflow-x: auto; white-space: pre;
		font-family: 'JetBrains Mono', 'Noto Sans Mono', monospace; font-size: 13.5px;
	}
	.box pre span.add { color: var(--ok); }
	.box pre span.del { color: var(--bad); }
	.askline { display: flex; gap: 9px; align-items: baseline; flex-wrap: wrap; color: var(--mut); font-size: 14.5px; }
	.askchip { display: inline-flex; align-items: center; gap: 5px; background: var(--card); color: var(--ink); border-radius: 4px; padding: 2px 9px; font-size: 13px; }
	.answered { color: var(--mut2); }

	.dock {
		position: sticky; bottom: 0; z-index: 5; background: var(--bg);
		padding-left: 16px; padding-right: 16px; padding-top: 10px;
	}
	.dock > * { max-width: 56rem; margin-left: auto; margin-right: auto; }
	.composerwrap { width: 100%; }
	.composer {
		background: var(--card); border-radius: 4px; box-shadow: inset 0 0 0 1px #342e29;
		display: flex; align-items: flex-end; gap: 8px; padding: 8px;
	}
	.composer textarea {
		flex: 1; background: transparent; border: 0; resize: none; color: var(--ink); font: inherit; line-height: 26px;
		padding: 6px 8px; max-height: 160px; outline: none;
	}
	.composer textarea::placeholder { color: var(--mut2); }
	.composer textarea:disabled { color: var(--mut2); }
	.sendbtn {
		width: 38px; height: 38px; flex: none; border-radius: 4px; border: 0; background: var(--accent); color: var(--accentink);
		display: grid; place-items: center; cursor: pointer;
	}
	.sendbtn:disabled { background: #3a332c; color: var(--mut2); box-shadow: none; cursor: default; }
	.stopbtn {
		display: inline-flex; align-items: center; gap: 7px; flex: none; height: 38px; padding: 0 14px; border-radius: 4px;
		border: 0; background: #3a332c; color: #fff; font-size: 14.5px; cursor: pointer;
	}
	.hint { color: var(--mut2); font-size: 12.5px; text-align: center; padding-top: 8px; }

	.panel {
		background: var(--card); border-radius: 4px; box-shadow: inset 0 0 0 1px #342e29;
		padding: 16px; margin-bottom: 12px; max-height: 58dvh; overflow-y: auto;
	}
	.panelkind { color: var(--mut2); font-size: 13px; margin-bottom: 6px; }
	.q { padding: 10px 2px 14px; }
	.q + .q { border-top: 1px solid var(--line); }
	.qhead { color: var(--mut2); font-size: 13px; margin-bottom: 4px; }
	.q h2 { font-size: 21px; line-height: 1.4; color: #fff; font-weight: 500; }
	.qnote { color: var(--mut); font-size: 14px; margin-top: 6px; }
	.qblock { background: var(--box); border-radius: 4px; box-shadow: inset 0 0 0 1px var(--line); margin-top: 10px; }
	.choices { display: flex; flex-direction: column; gap: 8px; margin-top: 14px; }
	.choice {
		display: flex; align-items: baseline; gap: 10px; text-align: left; width: 100%;
		background: var(--panel); color: var(--ink); border: 0; box-shadow: inset 0 0 0 1px var(--line);
		border-radius: 4px; padding: 11px 14px; font-size: 15.5px; cursor: pointer; flex-wrap: wrap;
	}
	.choice[data-picked='true'] { background: #382d23; box-shadow: inset 0 0 0 1px var(--accent); color: #fff; }
	.cmark { color: var(--accent); font-family: 'JetBrains Mono', 'Noto Sans Mono', monospace; font-size: 13.5px; flex: none; }
	.clabel { font-weight: 500; }
	.rec { color: var(--mut2); font-size: 13px; font-weight: 400; margin-left: 8px; }
	.cnote { color: var(--mut); font-size: 13.5px; flex-basis: 100%; padding-left: 34px; }
	.other { margin-top: 4px; }
	.other label { display: block; color: var(--mut); font-size: 13.5px; margin-bottom: 6px; }
	.other input {
		width: 100%; background: var(--box); border: 1px solid #7d7468; border-radius: 4px;
		color: var(--ink); font: inherit; padding: 11px 14px;
	}
	.panel .fine { margin: 10px 0 0; text-align: center; }

	@media (max-width: 640px) {
		main { padding: 18px 14px 28px; }
		.bub span { max-width: 85%; }
		.q h2 { font-size: 19px; }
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
