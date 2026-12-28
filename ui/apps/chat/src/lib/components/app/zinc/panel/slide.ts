// The sheet comes in from the right while the chat gives way, in one movement: its margin goes
// from off the screen to none. The chat's text takes its new width once, at the start.
const MS = 260;
const ease = (t: number) => 1 - (1 - t) ** 3;
const column = () => [...document.querySelectorAll<HTMLElement>('.nb-column, .nb-foot')];

export function unpin(): void {
	for (const el of column()) el.style.width = '';
}

export function slide(node: HTMLElement, _: unknown, options?: { direction?: 'in' | 'out' | 'both' }) {
	if (matchMedia('(prefers-reduced-motion: reduce)').matches) return { duration: 0 };
	// over the chat (a narrow screen): only the sheet moves; on a phone from below
	if (getComputedStyle(node).position === 'fixed') {
		const axis = matchMedia('(max-width: 767px)').matches ? 'Y' : 'X';
		return { duration: MS, easing: ease, css: (t: number) => `transform: translate${axis}(${(1 - t) * 100}%)` };
	}
	const space = node.offsetWidth + parseFloat(getComputedStyle(node).marginLeft);
	return () => {
		unpin();
		// measured where the movement ends: open coming in, gone going out
		const away = options?.direction === 'out' || node.inert;
		if (away) node.style.marginRight = `${-space}px`;
		const widths = column().map((el) => [el, el.getBoundingClientRect().width] as const);
		node.style.marginRight = '';
		for (const [el, w] of widths) el.style.width = `${w}px`;
		return { duration: MS, easing: ease, css: (t: number) => `margin-right: ${-(1 - t) * space}px` };
	};
}
