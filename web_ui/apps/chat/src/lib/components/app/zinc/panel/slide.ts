// The sheet comes in from the right and the chat gives way, frame by frame on one curve: the
// sheet's edge, the column's left edge and the message field move together, in one direction.
import { anchor } from './anchor';

const MS = 330;

/** CSS's `ease`: it starts softly, ends long, and no frame takes more than an eighth of the way */
export function ease(t: number): number {
	const at = (u: number, a: number, b: number) => 3 * (1 - u) ** 2 * u * a + 3 * (1 - u) * u * u * b + u ** 3;
	let lo = 0;
	let hi = 1;
	for (let i = 0; i < 24; i++) {
		const mid = (lo + hi) / 2;
		if (at(mid, 0.25, 0.25) < t) lo = mid;
		else hi = mid;
	}
	return t <= 0 ? 0 : t >= 1 ? 1 : at(lo, 0.1, 1);
}

const column = () => [...document.querySelectorAll<HTMLElement>('.nb-column, .nb-foot')];

export function unpin(): void {
	for (const el of column()) el.style.width = el.style.maxWidth = el.style.marginLeft = el.style.marginRight = '';
}

const place = (el: HTMLElement) => el.getBoundingClientRect().left - el.parentElement!.getBoundingClientRect().left;

export function slide(node: HTMLElement) {
	if (matchMedia('(prefers-reduced-motion: reduce)').matches) return { duration: 0 };
	// over the chat (a narrow screen): only the sheet moves; on a phone from below
	if (getComputedStyle(node).position === 'fixed') {
		const axis = matchMedia('(max-width: 767px)').matches ? 'Y' : 'X';
		return { duration: MS, easing: ease, css: (t: number) => `transform: translate${axis}(${(1 - t) * 100}%)` };
	}
	return () => {
		// asked again when the movement turns round: measure, then put back where it was
		const was = [node, ...column()].map((el) => [el, el.style.cssText] as const);
		// opening from shut, the lines are read as they were then; else as they are now, before
		// measuring moves anything
		const fresh = !node.inert && !was[0][1].includes('margin-right');
		let keep = fresh ? undefined : anchor();
		const box = document.querySelector('.nb-scroll');
		const at = box?.scrollTop ?? 0;
		unpin();
		node.style.marginRight = '';
		const space = node.offsetWidth + parseFloat(getComputedStyle(node).marginLeft);
		const measure = () => column().map((el) => ({ x: place(el), w: el.getBoundingClientRect().width }));
		const open = measure();
		node.style.marginRight = `${-space}px`;
		const shut = measure();
		if (fresh) keep = anchor();
		node.style.marginRight = '';
		// where a margin of nothing puts them (the scrollbar's room)
		const base = column().map((el) => ((el.style.marginLeft = '0'), place(el)));
		for (const [el, css] of was) el.style.cssText = css;
		// a measured width with less to scroll would have cut the place off
		if (box) box.scrollTop = at;
		const hold = keep!;
		const between = (a: number, b: number, t: number) => `${a + (b - a) * t}px`;
		return {
			duration: MS,
			easing: ease,
			tick: (t: number) => {
				node.style.marginRight = `${-(1 - t) * space}px`;
				column().forEach((el, i) => {
					if (!open[i] || !shut[i]) return;
					el.style.maxWidth = 'none';
					el.style.marginRight = 'auto';
					el.style.width = between(shut[i].w, open[i].w, t);
					el.style.marginLeft = between(shut[i].x - base[i], open[i].x - base[i], t);
				});
				hold();
			}
		};
	};
}
