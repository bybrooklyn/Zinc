// ZInC: a turn is one POST to zn, which stores it and runs the tools (docs/29). Without the
// conversations API it falls back to /v1/chat/completions with the messages in memory.
import { thinkingFields } from '#lib/utils/thinking.ts';
import type { ChatMessageTimings, ChatUploadedFile, DatabaseMessage, DatabaseMessageExtra, ToolStep } from '#lib/types/index.ts';
import { AttachmentType, MessageRole } from '#lib/enums/index.ts';
import { call, json, lostLink, stream } from '#lib/services/zn.service.ts';
import { conversationsStore } from '#lib/stores/conversations/index.svelte.ts';
import { settingsStore } from '#lib/stores/settings/index.svelte.ts';
import { replyDone, replyStarted } from '#lib/components/app/zinc/zinc-notify.ts';
import { goto } from '#lib/utils/navigation.ts';
import { RouterService } from '#lib/services/router.service.ts';
import { applyTool, type ToolEvent } from '#lib/components/app/zinc/steps/apply.ts';
import { next, type Activity, type Doing } from '#lib/components/app/zinc/steps/activity.ts';
import { trouble } from '#lib/components/app/zinc/steps/errors.ts';
import { arg, kindOf, label } from '#lib/components/app/zinc/steps/labels.ts';
import { heredocs } from '#lib/components/app/zinc/steps/heredoc.ts';
import { lineCount } from '#lib/components/app/notebook/entries.ts';
import { filesOf, mainFile } from '#lib/components/app/zinc/steps/files.ts';
import { titleOf } from '#lib/stores/conversations/local.ts';
import { panel } from '#lib/components/app/zinc/panel/panel.svelte.ts';
import { notices } from '#lib/components/app/notebook/notices.svelte.ts';
import { ReadAhead } from '#lib/components/app/zinc/read-ahead/read-ahead.ts';

type Delta = { choices?: { delta?: { content?: string; reasoning_content?: string } }[]; timings?: ChatMessageTimings; error?: { message?: string } };
type ZincEvent =
	| ToolEvent
	| { type: 'title'; title: string }
	| { type: 'start'; time?: number }
	| { type: 'stored'; id?: string; stats?: ChatMessageTimings };

const uid = () => Math.random().toString(36).slice(2, 10) + Date.now().toString(36);

class ChatStore {
	/** the conversation whose reply is streaming, if any */
	private loadingConv = $state<string | null>(null);
	private abort: AbortController | null = null;
	/** what the running reply is doing right now */
	activity = $state<Activity | null>(null);
	/** when answer text last came */
	heard = $state(0);
	/** "Try again" per failed reply */
	private retries = new Map<string, () => Promise<void>>();

	get isLoading(): boolean {
		return this.loadingConv !== null && this.loadingConv === (conversationsStore.activeConversation?.id ?? null);
	}
	isStreaming(): boolean {
		return this.isLoading;
	}
	get isReasoning(): boolean {
		const last = conversationsStore.activeMessages.at(-1);
		return this.isLoading && !!last?.reasoningContent && !last.content;
	}
	getAllLoadingChats(): string[] {
		return this.loadingConv ? [this.loadingConv] : [];
	}
	private doing(doing: Doing, what?: string) {
		this.activity = next(this.activity, doing, Date.now(), what);
	}

	retry(m: DatabaseMessage): void {
		if (this.loadingConv) return;
		const again = this.retries.get(m.id);
		if (again) return void again();
		// a failed reply reloaded from zn has no live retry registered: make it again
		if (m.role === MessageRole.ASSISTANT) void this.regenerateMessageWithBranching(m.id);
	}

	/** zn reads the message box ahead (src/server/chat_history/draft.zig); a chat with no conversation yet drafts as "new" */
	private ahead = new ReadAhead((d, signal) =>
		call(`/zinc/conversations/${encodeURIComponent(d.conversation)}/draft`, {
			body: JSON.stringify({ content: d.content, attachments: d.attachments, settings: this.turnSettings() }),
			headers: { 'Content-Type': 'application/json' },
			method: 'POST',
			signal
		})
	);

	/** the box changed (`pasted`: a paste); nothing happens while a reply streams or with read ahead off */
	readAhead(text: string, pasted = false, attachments: string[] = []): void {
		if (conversationsStore.mode !== 'full' || settingsStore.config.zincReadAhead === false || this.loadingConv) return this.ahead.clear();
		const id = conversationsStore.activeConversation?.id ?? 'new';
		if (pasted) this.ahead.pasted(id, text, attachments);
		else this.ahead.typed(id, text, attachments);
	}

	/** an attachment was added: upload it, then pre-read it (encode + prefill) at once */
	async attachReadAhead(files: ChatUploadedFile[], text: string): Promise<void> {
		if (conversationsStore.mode !== 'full' || settingsStore.config.zincReadAhead === false || this.loadingConv) return;
		const id = conversationsStore.activeConversation?.id ?? 'new';
		const ids: string[] = [];
		for (const f of files) {
			try {
				ids.push((await upload(f)).id);
			} catch {
				return;
			}
		}
		this.ahead.attached(id, text, ids);
	}

	clearReadAhead(): void {
		this.ahead.clear();
	}

	/** the settings a turn runs with: thinking level and tools, from the composer */
	private turnSettings() {
		const c = settingsStore.config;
		// the tools' mode is in zn's settings already; a turn takes on/off and the sampling basics
		const sampling = Object.fromEntries(
			['temperature', 'top_p', 'top_k', 'max_tokens', 'presence_penalty', 'frequency_penalty', 'repetition_penalty'].flatMap((k) => (String(c[k] ?? '').trim() !== '' && Number.isFinite(Number(c[k])) ? [[k, Number(c[k])]] : []))
		);
		// ZInC: rich answers on unless turned off, so a turn with them off is sent as before
		// every tool, always: what a guest may do is the server's say
		return { thinking: c.zincThinking ?? 'auto', tools: true, ...sampling, ...(c.zincRich !== false ? { rich: true } : {}) };
	}

	/** false: it was not sent, and belongs back in the field */
	async sendMessage(content: string, files: ChatUploadedFile[] = []): Promise<boolean> {
		const full = conversationsStore.mode === 'full';
		this.ahead.clear(); // the send is the real request: the draft in flight ends
		let conv = conversationsStore.activeConversation;
		let attachments: { id: string }[] = [];
		try {
			attachments = full ? await Promise.all(files.map(upload)) : [];
			if (!conv) {
				conv = await conversationsStore.createConversation();
				await goto(RouterService.chat(conv.id), { reset: false });
			}
		} catch (e) {
			const t = trouble(messageOf(e));
			// (a lost connection says itself)
			if (!(e instanceof TypeError)) notices.say({ text: t.text, detail: t.detail });
			return false;
		}
		const msgs = conversationsStore.activeMessages;
		const user: DatabaseMessage = {
			children: [],
			content,
			convId: conv.id,
			extra: files.map(toExtra),
			id: uid(),
			parent: msgs.at(-1)?.id ?? null,
			role: MessageRole.USER,
			timestamp: Date.now(),
			type: 'text'
		};
		conversationsStore.addMessageToActive(user);
		// named by the question until zn sends a title
		if (!conv.name && msgs.length === 1) conversationsStore.applyTitle(conv.id, titleOf([user]));
		void conversationsStore.save(conv.id, conversationsStore.activeMessages);
		await this.run(
			conv.id,
			full ? `/zinc/conversations/${encodeURIComponent(conv.id)}/messages` : '/v1/chat/completions',
			full ? { attachments: attachments.map((a) => a.id), content, settings: this.turnSettings() } : this.legacyBody()
		);
		return true;
	}

	async regenerateMessageWithBranching(messageId?: string): Promise<void> {
		const conv = conversationsStore.activeConversation;
		if (!conv || this.loadingConv) return;
		const msgs = conversationsStore.activeMessages;
		const i = messageId ? msgs.findIndex((m) => m.id === messageId) : msgs.length - 1;
		if (i >= 0 && msgs[i].role === MessageRole.ASSISTANT) msgs.splice(i);
		const full = conversationsStore.mode === 'full';
		await this.run(
			conv.id,
			full ? `/zinc/conversations/${encodeURIComponent(conv.id)}/regenerate` : '/v1/chat/completions',
			full ? { settings: this.turnSettings() } : this.legacyBody()
		);
	}

	stopGeneration(): void {
		const id = this.loadingConv;
		const reply = conversationsStore.activeMessages.at(-1);
		if (this.isLoading && reply?.role === MessageRole.ASSISTANT) reply.timings = { ...reply.timings, stopped: true };
		this.abort?.abort();
		this.abort = null;
		if (id && conversationsStore.mode === 'full')
			void call(`/zinc/conversations/${encodeURIComponent(id)}/stop`, { method: 'POST' }).catch(() => {});
	}
	stopGenerationForChat(id: string): void {
		if (id === this.loadingConv) this.stopGeneration();
	}

	/** "Answer now": the reply keeps streaming; zn ends the thinking/tools and answers with what it has */
	answerNow(): void {
		const id = this.loadingConv;
		if (id && conversationsStore.mode === 'full')
			void call(`/zinc/conversations/${encodeURIComponent(id)}/answer-now`, { method: 'POST' }).catch(() => {});
	}

	/** manual mode: Allow / Deny / Always for a waiting tool call; `note` is `show` choose's pick */
	async approve(step: ToolStep, decision: 'allow' | 'deny' | 'always', note?: string): Promise<void> {
		step.waiting = false;
		this.doing('running', label(step));
		const conversation = conversationsStore.activeConversation?.id;
		await json('/zinc/tools/approve', 'POST', { conversation, decision, id: step.id, ...(note ? { note } : {}) }).catch((e) => {
			step.waiting = true;
			notices.say({ text: 'Your answer didn’t reach Zinc.', detail: messageOf(e) });
		});
	}

	/** reattach to a reply still running in zn (after a reload or switching chats) */
	async reattach(convId: string): Promise<void> {
		if (conversationsStore.mode !== 'full' || this.loadingConv) return;
		await this.run(convId, `/zinc/conversations/${encodeURIComponent(convId)}/stream`, undefined, true);
		// stored as running, but zn runs it no more: it was cut
		const left = conversationsStore.activeMessages.find((m) => m.id === conversationsStore.partialId);
		if (left) left.timings = { ...left.timings, stopped: true, shutdown: true };
	}

	private legacyBody() {
		const c = settingsStore.config;
		const sys = (c.systemMessage as string | undefined)?.trim();
		const messages: unknown[] = sys ? [{ content: sys, role: 'system' }] : [];
		for (const m of conversationsStore.activeMessages) messages.push({ content: legacyContent(m), role: m.role });
		return { messages, stream: true, timings_per_token: true, ...thinkingFields(this.turnSettings().thinking) };
	}

	private async run(convId: string, path: string, body: unknown, quietIfNone = false) {
		const msgs = conversationsStore.activeMessages;
		msgs.push({
			children: [],
			content: '',
			convId,
			id: uid(),
			parent: msgs.at(-1)?.id ?? null,
			reasoningContent: '',
			role: MessageRole.ASSISTANT,
			timestamp: Date.now(),
			tools: [],
			type: 'text'
		});
		const m = msgs.at(-1)!;
		const ctl = (this.abort = new AbortController());
		this.loadingConv = convId;
		this.activity = null;
		this.doing('reading');
		let reached = false; // zn took the message and started on the reply
		const started = replyStarted();
		let text = '';
		let think = '';
		let frame = 0;
		const flush = () => {
			frame = 0;
			if (!text && !think) return;
			m.content += text;
			m.reasoningContent = (m.reasoningContent ?? '') + think;
			text = think = '';
		};
		// the turn is over with its last word: zn may still be naming the chat
		let over = false;
		const end = () => {
			if (over) return;
			over = true;
			if (frame) cancelAnimationFrame(frame);
			flush();
			if (quietIfNone && !m.content && !m.reasoningContent && !m.tools?.length) msgs.splice(msgs.indexOf(m), 1);
			// (a stopped run has no controller left; a newer run keeps its own state)
			if (this.abort === ctl || this.abort === null) {
				this.abort = null;
				this.loadingConv = null;
				this.activity = null;
			}
			panel.settle(convId, mainFile(filesOf(m.tools ?? [], convId)));
			if (!ctl.signal.aborted) replyDone(started, m.timings?.predicted_n);
			conversationsStore.touch(convId);
			void conversationsStore.save(convId, msgs);
		};
		// Zinc went away under it: what was written stays, and says so
		const cut = () => {
			flush();
			m.timings = { ...m.timings, stopped: true, shutdown: true };
			lostLink();
		};
		try {
			const whole = await stream(
				path,
				body,
				(event, data) => {
					// zn still runs the reply: its stored partial gives way to the replay
					const partial = quietIfNone && conversationsStore.partialId;
					if (partial) {
						conversationsStore.partialId = null;
						const i = msgs.findIndex((x) => x.id === partial);
						if (i >= 0) msgs.splice(i, 1);
					}
					if (event === 'zinc') {
						if ((data as ZincEvent).type === 'start') reached = true;
						flush(); // a step stands after the text that came before it
						this.onZinc(convId, m, data as ZincEvent);
						if ((data as ZincEvent).type === 'stored') end();
						return;
					}
					const d = data as Delta;
					if (d.error) throw new Error(d.error.message ?? 'server error');
					const delta = d.choices?.[0]?.delta;
					if (delta?.content) {
						text += delta.content;
						this.doing('answering');
						this.heard = Date.now();
					}
					if (delta?.reasoning_content) {
						think += delta.reasoning_content;
						this.doing('thinking');
					}
					if (d.timings) m.timings = d.timings;
					frame ||= requestAnimationFrame(flush);
				},
				ctl.signal
			);
			if (!whole && !over && !ctl.signal.aborted && (m.content || m.reasoningContent || m.tools?.length || reached)) cut();
		} catch (e) {
			const gone = e instanceof TypeError && !ctl.signal.aborted;
			if (!over && gone && (reached || (quietIfNone && (m.content || m.reasoningContent)))) cut();
			else if (!over && !quietIfNone && !(e instanceof DOMException && e.name === 'AbortError')) {
				m.error = gone ? { text: 'Not sent: Zinc wasn’t answering.', detail: messageOf(e) } : trouble(messageOf(e));
				this.retries.set(m.id, async () => {
					// a message zn never took is sent again as it was; else the reply is made again
					if (reached || conversationsStore.mode !== 'full') return this.regenerateMessageWithBranching(m.id);
					msgs.splice(msgs.indexOf(m), 1);
					await this.run(convId, path, body);
				});
			}
		} finally {
			end();
		}
	}

	private onZinc(convId: string, m: DatabaseMessage, ev: ZincEvent) {
		if (ev.type === 'title') return conversationsStore.applyTitle(convId, (ev as { title: string }).title);
		if (ev.type === 'stored') {
			const stats = (ev as { stats?: ChatMessageTimings }).stats;
			if (stats) m.timings = stats;
			return;
		}
		if (ev.type === 'start') {
			const at = (ev as { time?: number }).time;
			// seconds or milliseconds
			if (at) m.began = at < 1e11 ? at * 1000 : at;
		}
		if (!String(ev.type).startsWith('tool_')) return; // start and newer kinds
		m.tools ??= []; // two lines: `??=` hands back the plain array, not the reactive one
		const tools = m.tools;
		applyTool(tools, ev as ToolEvent, m.content.length, Date.now(), m.reasoningContent?.length);
		const id = (ev as ToolEvent).id;
		const step = tools.find((t) => t.id === id) ?? tools.findLast((t) => t.ok === undefined);
		if (!step) return;
		const written = arg(step, 'path') || heredocs(arg(step, 'code')).files.at(-1)?.path;
		const kind = kindOf(step.name);
		if (written && step.ok !== false && (kind === 'write' || kind === 'edit' || kind === 'run'))
			panel.follow(convId, written, Math.max(lineCount(step), ...heredocs(arg(step, 'code')).files.map((f) => f.content.split('\n').length)));
		if (tools.some((t) => t.waiting)) this.doing('waiting');
		else if (step.ok !== undefined) this.doing('digesting');
		else if (step.writing) this.doing('writing', arg(step, 'path') || undefined);
		else this.doing('running', label(step));
	}
}

const messageOf = (e: unknown) => (e instanceof Error ? e.message : String(e));

async function upload(f: ChatUploadedFile): Promise<{ id: string }> {
	const name = (f.file as File & { webkitRelativePath?: string }).webkitRelativePath || f.name;
	const r = await call('/zinc/files', { body: f.file, headers: { 'X-Filename': encodeURIComponent(name) }, method: 'POST' });
	return r.json();
}

function toExtra(f: ChatUploadedFile): DatabaseMessageExtra {
	return f.type.startsWith('image/') && f.preview
		? { base64Url: f.preview, name: f.name, type: AttachmentType.IMAGE }
		: { content: f.textContent ?? '', name: f.name, type: AttachmentType.TEXT };
}

/** the /v1 fallback: images as data URLs, text files inline */
function legacyContent(m: DatabaseMessage) {
	if (!m.extra?.length) return m.content;
	const parts: unknown[] = [];
	for (const x of m.extra) {
		if (x.type === AttachmentType.IMAGE) parts.push({ image_url: { url: x.base64Url }, type: 'image_url' });
		else if ('content' in x && x.content) parts.push({ text: `${x.name}:\n\`\`\`\n${x.content}\n\`\`\``, type: 'text' });
	}
	parts.push({ text: m.content, type: 'text' });
	return parts;
}

export const chatStore = new ChatStore();
