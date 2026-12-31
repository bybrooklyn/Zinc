<script lang="ts">
	// The seam between the list and the chat: dragged for the list's width, pulled far in it
	// folds to the rail, twice clicked it takes the usual width again. As the file sheet's seam.
	import { uiStore } from '#lib/stores/index.ts';
	import { anchor } from '../zinc/panel/anchor.ts';
	import { fitSide, SIDE_FOLD, SIDE_MAX, SIDE_MIN, SIDE_STEP, SIDE_USUAL } from './side.ts';

	/** holds the line being read while the chat takes its new width */
	function steady(): () => void {
		const hold = anchor(false);
		const col = document.querySelector('.nb-column');
		if (!col) return () => {};
		const sizes = new ResizeObserver(hold);
		sizes.observe(col);
		// a fold is still under way when the pointer lets go
		return () => void setTimeout(() => sizes.disconnect(), 400);
	}

	function drag(e: PointerEvent) {
		if (e.button !== 0) return;
		const grip = e.currentTarget as HTMLElement;
		const frame = grip.parentElement!;
		const was = uiStore.sidebarWidth;
		const done = steady();
		let moving: ReturnType<typeof setTimeout> | undefined;
		e.preventDefault();
		grip.setPointerCapture(e.pointerId);
		frame.classList.add('nb-sizing');
		const move = (m: PointerEvent) => {
			const x = m.clientX - frame.getBoundingClientRect().left;
			const fold = x < SIDE_FOLD;
			if (uiStore.isSidebarExpanded === fold) {
				uiStore.isSidebarExpanded = !fold;
				// folding and opening move, only the dragging itself follows at once
				frame.classList.add('nb-snap');
				clearTimeout(moving);
				moving = setTimeout(() => frame.classList.remove('nb-snap'), 300);
			}
			if (!fold) uiStore.sidebarWidth = fitSide(x);
		};
		const end = () => {
			grip.removeEventListener('pointermove', move);
			frame.classList.remove('nb-sizing', 'nb-snap');
			// folded, the width from before the drag is the one to open to
			uiStore.setSidebarWidth(uiStore.isSidebarExpanded ? uiStore.sidebarWidth : was);
			done();
		};
		grip.addEventListener('pointermove', move);
		grip.addEventListener('lostpointercapture', end, { once: true });
	}

	function set(width: number | null) {
		const done = steady();
		uiStore.setSidebarWidth(width);
		done();
	}
	function nudge(e: KeyboardEvent) {
		const by = { ArrowLeft: -SIDE_STEP, ArrowRight: SIDE_STEP }[e.key];
		if (by) (e.preventDefault(), set(fitSide((uiStore.sidebarWidth ?? SIDE_USUAL) + by)));
	}
</script>

<!-- svelte-ignore a11y_no_noninteractive_element_interactions, a11y_no_noninteractive_tabindex -->
<div aria-label="Width of the chat list" aria-orientation="vertical" aria-valuemax={SIDE_MAX} aria-valuemin={SIDE_MIN} aria-valuenow={fitSide(uiStore.sidebarWidth ?? SIDE_USUAL)} class="nb-side-grip" ondblclick={() => set(null)} onkeydown={nudge} onpointerdown={drag} role="separator" tabindex="0"></div>
