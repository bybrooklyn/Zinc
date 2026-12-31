// A source's badge in the text: the site's icon as zn has it, else its first letter. Text and
// a same-origin picture only; nothing of the model's is read as HTML.
import { MARK } from '../zinc/steps/cites.ts';
import { site } from '../zinc/steps/web.ts';
import type { Source } from '#lib/types/database.d.ts';

/** a quiet colour that stays with the site */
export const hue = (name: string) => ['#6b7280', '#c2553b', '#4b7a57', '#8a6d3b', '#5f7d8c'][[...name].reduce((n, c) => n + c.charCodeAt(0), 0) % 5];

/** the site's icon from any of its pages that has one */
export const iconFor = (sources: Source[], name: string) => sources.find((s) => site(s.url) === name && s.icon?.startsWith('/zinc/'))?.icon;

export const badges = (sources: Source[]) => (root: HTMLElement) => {
	const dress = () => {
		for (const a of root.querySelectorAll<HTMLAnchorElement>(`a[title^="${MARK}"]`)) {
			const name = site(a.href);
			let fav = a.querySelector<HTMLElement>('.nb-fav');
			if (!fav) {
				fav = document.createElement('span');
				fav.className = 'nb-fav';
				fav.setAttribute('aria-hidden', 'true');
				fav.style.background = hue(name);
				fav.textContent = name[0]?.toUpperCase() ?? '';
				a.prepend(fav);
			}
			// the icon may come after the badge: it lies over the letter, so the width stays
			const icon = iconFor(sources, name);
			if (icon && !fav.dataset.icon) {
				fav.dataset.icon = icon;
				const img = document.createElement('img');
				img.alt = '';
				img.onerror = () => img.remove();
				img.src = `.${icon}`;
				fav.append(img);
			}
		}
	};
	dress();
	const seen = new MutationObserver(dress);
	seen.observe(root, { childList: true, subtree: true });
	return () => seen.disconnect();
};
