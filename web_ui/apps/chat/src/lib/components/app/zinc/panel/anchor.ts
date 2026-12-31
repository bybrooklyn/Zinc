// Keeps the line being read at its height while the sheet moves. Loaded with the page, so it
// has already seen the click that opens the sheet for the first time.

/** what was last clicked in the chat, and how high it stood then */
let clicked: { el: Element; top: number; at: number } | undefined;
if (typeof document !== 'undefined')
	document.addEventListener(
		'click',
		(e) => {
			const el = (e.target as Element).closest?.('.nb-scroll *');
			if (el) clicked = { el, top: el.getBoundingClientRect().top, at: performance.now() };
		},
		true
	);

/** hold the line she is on where it is while the text takes its new width.
 *  `byClick` false: whatever was clicked, the line at the top is the one read. */
export function anchor(byClick = true): () => void {
	const box = document.querySelector<HTMLElement>('.nb-scroll');
	const col = box?.querySelector<HTMLElement>('.nb-column');
	if (!box || !col) return () => {};
	const r = box.getBoundingClientRect();
	const seen = (el: Element) => el.isConnected && el.getBoundingClientRect().bottom > r.top && el.getBoundingClientRect().top < r.bottom;
	let el: Element | null | undefined;
	let top = 0;
	// just clicked: the text has taken its new width by now, so where it stood then
	if (byClick && clicked?.el.isConnected && performance.now() - clicked.at < 500) ({ el, top } = clicked);
	// the line clicked before, while it is on the screen (closing keeps it too)
	else if (byClick && clicked && seen(clicked.el)) ({ el } = clicked);
	// at the end it stays at the end
	else if (box.scrollHeight - box.clientHeight - box.scrollTop < 40) {
		return () => {
			col.style.paddingBottom = '';
			box.scrollTop = box.scrollHeight;
		};
	} else el = document.elementFromPoint(r.left + r.width / 2, r.top + 80)?.closest('.nb-column *');
	if (el && !top) top = el.getBoundingClientRect().top;
	return () => {
		col.style.paddingBottom = '';
		if (!el?.isConnected) return;
		// the chat must not run to its end meanwhile
		box.dispatchEvent(new CustomEvent('nbhold'));
		let by = el.getBoundingClientRect().top - top;
		// a line near the end needs room under it to stay where it is
		const short = box.scrollTop + by - (box.scrollHeight - box.clientHeight);
		if (short > 0) col.style.paddingBottom = `${parseFloat(getComputedStyle(col).paddingBottom) + short}px`;
		by = el.getBoundingClientRect().top - top;
		box.scrollTop += by;
	};
}
