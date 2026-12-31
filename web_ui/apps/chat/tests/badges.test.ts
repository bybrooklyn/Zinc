import { expect, test } from 'bun:test';
import { iconFor } from '../src/lib/components/app/notebook/badges.ts';
import { mark } from '../src/lib/components/app/zinc/steps/cites.ts';

const sources = [
	{ n: 1, url: 'https://www.place-du-trocadero.fr/a', title: 'A' },
	{ n: 2, url: 'https://matadornetwork.com/b', title: 'B' },
	{ n: 3, url: 'https://toureiffel.paris/c', title: 'C' },
	{ n: 4, url: 'https://toureiffel.paris/d', title: 'D', icon: '/zinc/icon/t' }
];
const shown = (t: string) => mark(t, sources).replace(/\u00a0\[([^\]]*)\]\([^)]*\)/g, ' <$1>');

test('a name that only repeats its badge is shown once', () => {
	expect(shown('Sources: [1] place-du-trocadero.fr, [3] toureiffel.paris (official), [2] Matadornetwork, [3] www.toureiffel.paris.')).toBe(
		'Sources: <place-du-trocadero.fr> , <toureiffel.paris> (official), <matadornetwork.com> , <toureiffel.paris> .'.replace(/> ([,.])/g, '>$1')
	);
});

test('a name that is part of a sentence stays', () => {
	for (const t of ['[2] Matadornetwork says more.', '[2] matadornetwork.community', '[2] toureiffel.paris, too', '[1] place-du-trocadero.fr/page'])
		expect(shown(t)).toEndWith(t.slice(3));
});

test('a badge takes the icon from any page of its site', () => {
	expect(iconFor(sources, 'toureiffel.paris')).toBe('/zinc/icon/t');
	expect(iconFor(sources, 'matadornetwork.com')).toBeUndefined();
});
