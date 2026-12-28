// An answer's citations: numbered from 1 in the order it cites, one per page; in the text a
// small mark with the site's name. A number with no source is dropped.
import type { Source } from '#lib/types/database.d.ts';
import { site } from './web.ts';

const RUN = /(?<![\w\\])((?:\[\d{1,3}\](?:[ ,]*(?=\[\d))?)+)(?![(:\]])/g;
const CODE = /(```[\s\S]*?(?:```|$)|`[^`\n]*`)/;
export const MARK = 'Source: ';

const prose = (text: string, f: (s: string) => string) =>
	text
		.split(CODE)
		.map((s, i) => (i % 2 ? s : f(s)))
		.join('');

/** the pages this answer cites, in the order it cites them */
export function cited(content: string, sources: Source[]): Source[] {
	const byN = new Map(sources.map((s) => [s.n, s]));
	const out = new Map<string, Source>();
	prose(content, (s) => {
		for (const run of s.matchAll(RUN))
			for (const n of run[1].matchAll(/\d+/g)) {
				const src = byN.get(Number(n[0]));
				if (src && !out.has(src.url)) out.set(src.url, src);
			}
		return s;
	});
	return [...out.values()];
}

// after a badge: a word that only says the site again, before punctuation or the line's end
const AGAIN = /\u0001([^\u0001]*)\u0001([ \t]+(?:www\.)?([\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)*)(?=[ \t]*(?:[,;()|]|\.(?!\w)|$)))?/gmu;

/** "en.wikipedia.org": the domain and the site's name, "wikipedia" */
function namesOf(url: string): string[] {
	const domain = site(url).replace(/^www\./, '').toLowerCase();
	const l = domain.split('.');
	return [domain, l[l.length > 2 && l[l.length - 2].length <= 3 ? l.length - 3 : l.length - 2] ?? domain];
}

export function mark(text: string, sources: Source[]): string {
	if (!sources.length) return text;
	const byN = new Map(sources.map((s) => [s.n, s]));
	return prose(text, (s) =>
		s.replace(/\u0001/g, '').replace(/ ?(?<![\w\\])((?:\[\d{1,3}\](?:[ ,]*(?=\[\d))?)+)(?![(:\]])/g, (_, run: string) => {
			const pages = new Map<string, Source>();
			for (const n of run.matchAll(/\d+/g)) {
				const src = byN.get(Number(n[0]));
				if (src && /^https?:/i.test(src.url)) pages.set(src.url, src);
			}
			const [p, ...more] = pages.values();
			if (!p) return '';
			const where = site(p.url);
			const title = `${MARK}${[p, ...more].map((s) => `${s.title || site(s.url)} · ${site(s.url)}`).join('; ')}`.replace(/["\\\n]/g, ' ');
			const name = where.replace(/[[\]]/g, '') + (more.length ? ` +${more.length}` : '');
			// a space that does not break: the badge never leaves the word before it
			return `\u00a0[${name}](${p.url.replace(/\(/g, '%28').replace(/\)/g, '%29').replace(/ /g, '%20')} "${title}")\u0001${[p, ...more].flatMap((s) => namesOf(s.url)).join(' ')}\u0001`;
		}).replace(AGAIN, (_, names: string, repeat?: string, word?: string) => (word && names.split(' ').includes(word.toLowerCase()) ? '' : (repeat ?? '')))
	);
}
