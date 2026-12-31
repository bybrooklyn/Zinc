// A command's output in quiet colours: the program's own (ANSI) where it sends any, else errors
// red, warnings yellow and file:line orange. No escape is ever shown.
import type { Token } from './tokens.ts';

const FG: Record<number, string> = { 31: 'nb-o-err', 91: 'nb-o-err', 33: 'nb-o-warn', 93: 'nb-o-warn', 32: 'nb-o-good', 92: 'nb-o-good', 34: 'nb-o-place', 35: 'nb-o-place', 36: 'nb-o-place', 94: 'nb-o-place', 95: 'nb-o-place', 96: 'nb-o-place' };
// eslint-disable-next-line no-control-regex
const ESCAPE = /\x1b(\[[0-9;?]*[ -/]*[@-~]|\][^\x07\x1b]*(\x07|\x1b\\)?|.?)/g;
// eslint-disable-next-line no-control-regex
const CONTROL = /[\x00-\x08\x0b-\x1f\x7f]/g;
const PLACE = /((?:[\w.-]+[/\\])*[\w-]+\.[a-z]{1,5}:\d+(?::\d+)?)/i;
const ERROR = /^\s*(error(\[\w+\])?:?|fatal\b|panicked\b|thread .* panicked|Traceback\b)|\berror(\[\w+\])?:/i;
const WARNING = /^\s*warning\b|\bwarning:/i;

function ansi(line: string): Token[] {
	const out: Token[] = [];
	let cls: string | undefined;
	let from = 0;
	const put = (to: number) => {
		const text = line.slice(from, to).replace(CONTROL, '');
		if (text) out.push({ text, cls });
	};
	for (const m of line.matchAll(ESCAPE)) {
		put(m.index);
		from = m.index + m[0].length;
		if (!m[1].startsWith('[') || !m[1].endsWith('m')) continue;
		for (const code of m[1].slice(1, -1).split(';').map(Number)) {
			if (code === 0 || code === 39) cls = undefined;
			else if (FG[code]) cls = FG[code];
		}
	}
	put(line.length);
	return out;
}

export function outputTokens(lines: string[]): Token[][] {
	return lines.map((raw) => {
		// a progress line keeps only what was written over it last
		const line = raw.replace(/\r+$/, '').split('\r').at(-1)!.replace(/\t/g, '    ');
		const tokens = ansi(line);
		if (tokens.some((t) => t.cls)) return tokens;
		const text = tokens.map((t) => t.text).join('');
		const cls = ERROR.test(text) ? 'nb-o-err' : WARNING.test(text) ? 'nb-o-warn' : undefined;
		return text.split(PLACE).flatMap((part, i) => (part ? [{ text: part, cls: i % 2 ? 'nb-o-file' : cls }] : []));
	});
}
