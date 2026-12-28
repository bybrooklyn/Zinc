// Every movement's curve (the clickable demo's); the times stand beside what moves.
export const EASE = 'cubic-bezier(0.22, 0.8, 0.24, 1)';
export const still = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

/** a message just written rises into place, 300 ms */
export function rise(node: Element) {
	if (!still()) node.animate([{ opacity: 0, transform: 'translateY(14px)' }, { opacity: 1, transform: 'none' }], { duration: 300, easing: EASE });
}

const FADE_MS = 280;
/**
 * The words of a streaming answer come in softly, and nothing moves. The prose is re-drawn
 * as it grows, so what is young enough is wrapped again each time, as far along as it was.
 * Text nodes are only split and wrapped: nothing is read as HTML.
 */
export function words(root: HTMLElement) {
	if (still()) return;
	let seen = root.textContent!.length;
	let marks: { from: number; at: number }[] = [];
	const watch = new MutationObserver(() => {
		const now = performance.now();
		const length = root.textContent!.length;
		marks = marks.filter((m) => now - m.at < FADE_MS && m.from < length);
		if (length > seen) marks.push({ from: seen, at: now });
		seen = length;
		if (!marks.length) return;
		const walk = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
		const texts: [Text, number][] = [];
		for (let n = walk.nextNode() as Text | null, pos = 0; n; n = walk.nextNode() as Text | null) {
			if (pos + n.length > marks[0].from) texts.push([n, pos]);
			pos += n.length;
		}
		for (const [text, pos] of texts) {
			const parent = text.parentElement!;
			// code, formulas and pictures stay whole; a block's own text is the renderer's
			if (parent.closest('pre, svg, .katex, .nb-new') || !parent.closest('p, li, td, th, h1, h2, h3, h4, h5, h6, blockquote')) continue;
			// from the end, so the earlier offsets keep holding
			let end = text.length;
			for (let i = marks.length - 1; i >= 0 && end > 0; i--) {
				const start = Math.max(0, marks[i].from - pos);
				if (start >= end) continue;
				const piece = text.splitText(start);
				if (end - start < piece.length) piece.splitText(end - start);
				const span = document.createElement('span');
				span.className = 'nb-new';
				span.style.animationDelay = `${marks[i].at - now}ms`;
				piece.replaceWith(span);
				span.append(piece);
				end = start;
			}
		}
		watch.takeRecords();
	});
	watch.observe(root, { childList: true, subtree: true, characterData: true });
	return () => watch.disconnect();
}
