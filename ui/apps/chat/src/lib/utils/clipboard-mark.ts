// A copy is said where it was asked: the button shows a check for a moment.
let last: HTMLElement | null = null;
if (typeof document !== 'undefined')
	document.addEventListener('click', (e) => (last = (e.target as Element).closest?.('button') ?? null), true);

export function copied(): void {
	const button = last;
	if (!button) return;
	button.classList.add('nb-copied');
	setTimeout(() => button.classList.remove('nb-copied'), 1500);
}
