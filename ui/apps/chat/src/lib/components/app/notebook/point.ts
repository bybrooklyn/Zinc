// The point a long thought is on right now, in the thought's own words: the first sentence of its
// newest paragraph or list item that says something. No model is asked for it.

export const DRAFTING = 'drafting the code';

const OPENER = /^(?:(?:hmm+|wait|actually|ok(?:ay)?|so|now|but|and|also|alright|right|well|oh|yes|no|good|great|then|next|first|finally)\b[\s,.:;!-]*|(?:let me|let's|i should|i need to|i want to|i'll|i will|i can|we need to|we should)\b[\s,]*(?:also |now |first |just )?)+/i;
// about the person, or talk with itself that carries no point
const SKIP = /^(the user|user\b|they\b|that's|this is (?:fine|good|correct|wrong)|looks (?:good|fine)|done\b|perfect\b|see\b|think\b|you know|hold on|is\b|are\b|was\b|were\b|be\b|or\b|which\b|for everyone\b)|\bwait\b|->|→| \| /i;
/** a line of code, not of prose */
const code = (l: string) => /^( {4}|\t)/.test(l) || /[{};]\s*$|^\s*(fn|def|let|const|var|import|use|pub|return|#include)\b.*[(=;{]|=>|::\w+\(|^\s*[<$]/.test(l);
const plain = (t: string) => t.replace(/\[([^\]]*)\]\([^)]*\)/g, '$1').replace(/\*\*|__|`|^#+\s*/g, '').replace(/\s+/g, ' ').trim();

/** paragraphs and list items of the prose, oldest first; `open` if it ends inside a code block */
function blocks(thought: string): { open: boolean; out: string[] } {
	const out: string[] = [];
	let fenced = false;
	let fresh = true;
	for (const line of thought.split('\n')) {
		if (/^\s*```/.test(line)) {
			fenced = !fenced;
			fresh = true;
			continue;
		}
		if (fenced) continue;
		const item = /^\s*(?:[-*•]|\d+[.)])\s+/.exec(line);
		if (!line.trim() || code(line)) fresh = true;
		else if (item || /^#+\s/.test(line)) {
			out.push(line.slice(item?.[0].length ?? 0));
			fresh = !item;
		} else if (fresh) {
			out.push(line);
			fresh = false;
		} else out[out.length - 1] += ` ${line}`;
	}
	return { open: fenced, out };
}

function sentence(block: string, finished: boolean): string | undefined {
	const parts = plain(block).split(/(?<=[.!?:])\s+/);
	// the last one may still be coming
	if (!finished && !/[.!?:]$/.test(parts.at(-1)!)) parts.pop();
	for (const part of parts) {
		let s = part.replace(OPENER, '').replace(/[\s.:;,]+$/, '');
		// it begins as a sentence does, not in the middle of one or with signs
		if (!/^[\p{Lu}"'`]/u.test(part) || !/^[\p{L}"']/u.test(s)) continue;
		if (SKIP.test(s) || s.split(' ').filter((w) => /\p{L}{2,}/u.test(w)).length < 4) continue;
		// mostly signs: a formula or code in a line of its own
		if ((s.match(/[{}()[\]=<>|\\+*&^$]/g)?.length ?? 0) > s.length / 12) continue;
		if (s.endsWith('?')) continue;
		if (/^\p{Ll}\p{Ll}+\b/u.test(s)) s = s[0].toUpperCase() + s.slice(1);
		return s;
	}
	return undefined;
}

/** undefined: nothing suitable, so what stood before stays */
export function pointOf(thought: string): string | undefined {
	const tail = thought.slice(-4000);
	// a cut through a code block is told by the whole text
	const fences = thought.match(/^\s*```/gm)?.length ?? 0;
	if (fences % 2) return DRAFTING;
	const { out } = blocks((tail.match(/^\s*```/gm)?.length ?? 0) % 2 ? `\`\`\`\n${tail}` : tail);
	const lines = tail.trimEnd().split('\n').slice(-8);
	if (lines.length === 8 && lines.filter(code).length >= 5) return DRAFTING;
	for (let i = out.length - 1; i >= Math.max(0, out.length - 6); i--) {
		const s = sentence(out[i], i < out.length - 1);
		if (s) return s.length > 140 ? `${s.slice(0, 139).trimEnd()}…` : s;
	}
	return undefined;
}
