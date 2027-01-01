import { AttachmentType } from '#lib/enums/index.ts';
import type { ChatMessageTimings, ChatMessageType, ChatRole } from '#lib/types/chat.js';

export interface DatabaseConversation {
	currNode: string | null;
	id: string;
	lastModified: number;
	name: string;
}

export interface DatabaseMessageExtraImageFile {
	type: AttachmentType.IMAGE;
	name: string;
	size?: number;
	base64Url: string;
}

export interface DatabaseMessageExtraLegacyContext {
	type: AttachmentType.LEGACY_CONTEXT;
	name: string;
	size?: number;
	content: string;
}

export interface DatabaseMessageExtraTextFile {
	type: AttachmentType.TEXT;
	name: string;
	size?: number;
	content: string;
}

export type DatabaseMessageExtra =
	| DatabaseMessageExtraImageFile
	| DatabaseMessageExtraTextFile
	| DatabaseMessageExtraLegacyContext;

export interface DatabaseMessage {
	id: string;
	convId: string;
	type: ChatMessageType;
	timestamp: number;
	role: ChatRole;
	content: string;
	parent: string | null;
	thinking?: string;
	reasoningContent?: string;
	children: string[];
	extra?: DatabaseMessageExtra[];
	timings?: ChatMessageTimings;
	model?: string;
	/** ZInC: the tool calls zn ran for this reply */
	tools?: ToolStep[];
	/** ZInC: the reply's text per round; content is their join */
	parts?: string[];
	/** ZInC: when zn started on it (its clock); live only */
	began?: number;
	/** ZInC: why the reply could not be made */
	error?: { text: string; detail?: string };
}

/** ZInC: a numbered source under the answer */
export interface Source {
	n: number;
	title: string;
	url: string;
	domain?: string;
	/** the site's icon, served by zn */
	icon?: string;
}

/** ZInC: one picture `show` put in front of the person (docs/29); chart/mermaid instead of url for draw */
export interface ShownItem {
	url?: string;
	name?: string;
	caption?: string;
	label?: string;
	/** where it came from: a workspace path or the page's address */
	source?: string;
	mime?: string;
	/** a zinc-ui chart block's JSON source (draw) */
	chart?: string;
	/** mermaid source (draw) */
	mermaid?: string;
	title?: string;
}

/** ZInC: a `show` choose waiting for the person's pick */
export interface ShowAsk {
	question: string;
	options: { n: number; label: string; caption?: string; url?: string; source?: string }[];
}

/** ZInC: one tool call zn ran (docs/29's tool_start / tool_approval / tool_end) */
export interface ToolStep {
	id: string;
	name: string;
	args?: unknown;
	summary?: string;
	ok?: boolean;
	ms?: number;
	preview?: string;
	sources?: Source[];
	files?: { name: string; url: string }[];
	/** `show`: the pictures put in front of the person */
	shown?: ShownItem[];
	/** `show` choose: the question waiting for a pick */
	showAsk?: ShowAsk;
	/** waiting for Allow / Deny / Always (manual mode) */
	waiting?: boolean;
	/** why zn asks: manual_mode, untrusted_text or holds_key */
	reason?: string;
	/** how far the widest yes goes: tool_in_chat, site_in_chat or once */
	scope?: string;
	/** the model's own words for the call */
	description?: string;
	/** content parts written before the call (stored and live) */
	after?: number;
	/** characters of the reply before the call, as seen live */
	at?: number;
	/** characters of reasoning before the call, as seen live */
	thoughtAt?: number;
	/** zn's past-tense words for a finished call */
	done?: string;
	/** the model is still writing the call's arguments */
	writing?: boolean;
	/** the arguments as far as they are written */
	input?: Record<string, string>;
	/** a command's output as it came */
	output?: string;
	file?: { path: string; added?: number; removed?: number; lines?: number };
	/** unified diff of a written or edited file */
	diff?: string;
	/** why a call never ran */
	dropped?: string;
	/** this browser's clock, for the running time */
	startedAt?: number;
}
