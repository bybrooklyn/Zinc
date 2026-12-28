// Searching and reading pages, said in one line; a page that would not open says why in
// words, never by an error's code name.
import type { Source, ToolStep } from '#lib/types/database.d.ts';
import { arg, kindOf, stateOf } from './labels.ts';

export function site(url: string): string {
	try {
		return new URL(url).hostname.replace(/^www\./, '');
	} catch {
		return url;
	}
}

export function whyNot(summary: string): string {
	const s = summary ?? '';
	if (/HTTP (401|403|451)/.test(s)) return 'it blocks programs';
	if (/HTTP 429/.test(s)) return 'it is limiting requests';
	if (/HTTP (404|410)/.test(s)) return 'the page is not there';
	if (/HTTP 5\d\d/.test(s)) return 'the site has a problem';
	if (/url_not_allowed/.test(s)) return 'it is outside the allowed sites';
	if (/Unsupported type/i.test(s)) return 'it is not a page of text';
	if (/HeadersOversize|TooLarge|StreamTooLong/i.test(s)) return 'the site sends more than can be read';
	if (/Timeout|timed out/i.test(s)) return 'it took too long';
	return 'it did not answer';
}

/** one step's own words inside an opened group */
export function webLine(t: ToolStep): string {
	const failed = stateOf(t) === 'failed' || stateOf(t) === 'skipped';
	const own = (t.description || arg(t, 'description')).trim();
	if (kindOf(t.name) === 'search') {
		const words = own || arg(t, 'query') || 'the web';
		if (failed) return `the search for ${arg(t, 'query') || words} found nothing`;
		return own || `Searched for ${words}`;
	}
	const where = site(arg(t, 'url')) || 'a page';
	if (failed) return `could not open ${where} (${whyNot(t.summary ?? '')})`;
	return own || `${t.ok === undefined ? 'Reading' : 'Read'} ${where}`;
}

export function webLabel(steps: ToolStep[]): string {
	const busy = steps.some((t) => t.ok === undefined);
	const searches = steps.filter((t) => kindOf(t.name) === 'search');
	const pages = [...new Set(steps.filter((t) => kindOf(t.name) === 'fetch' && stateOf(t) !== 'failed' && stateOf(t) !== 'skipped').map((t) => site(arg(t, 'url'))).filter(Boolean))];
	const out: string[] = [];
	if (searches.length) {
		const q = arg(searches[0], 'query');
		out.push(`${busy ? 'Searching' : 'Searched'} for ${q || 'the web'}${searches.length > 1 ? ` and ${searches.length - 1} more` : ''}`);
	}
	if (pages.length) out.push(`${busy ? 'reading' : 'read'} ${pages[0]}${pages.length > 1 ? ` and ${pages.length - 1} more` : ''}`);
	if (!out.length) return webLine(steps[0]);
	const text = out.join(', ');
	return text.charAt(0).toUpperCase() + text.slice(1);
}

/** one icon per site, as zn serves them */
export function icons(sources: Source[], max = 5): string[] {
	return [...new Set(sources.map((s) => s.icon).filter((i): i is string => !!i && i.startsWith('/zinc/')))].slice(0, max);
}
