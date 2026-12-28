// highlight.js languages on first use, as trees (never as HTML).
import { createLowlight } from 'lowlight';
import { HIGHLIGHT_LANGUAGE_ALIASES, HIGHLIGHT_LANGUAGE_LOADERS, HIGHLIGHT_SUB_LANGUAGES } from '#lib/llama-ui/utils/highlight-languages.ts';
import { tokenLines, type Node, type Token } from './tokens.ts';

const lowlight = createLowlight();
const loading = new Map<string, Promise<void>>();

export function languageOf(nameOrPath: string): string | undefined {
	const base = nameOrPath.split('/').pop()!.toLowerCase();
	const key = base === 'dockerfile' || base === 'makefile' ? base : (base.split('.').pop() ?? '');
	const name = HIGHLIGHT_LANGUAGE_ALIASES[key] ?? key;
	return Object.hasOwn(HIGHLIGHT_LANGUAGE_LOADERS, name) && name !== 'plaintext' ? name : undefined;
}

export function load(name: string): Promise<void> {
	let p = loading.get(name);
	if (!p) {
		p = (async () => {
			for (const sub of HIGHLIGHT_SUB_LANGUAGES[name] ?? []) void load(sub);
			lowlight.register(name, (await HIGHLIGHT_LANGUAGE_LOADERS[name]()).default);
		})();
		loading.set(name, p);
	}
	return p;
}

export function tokens(code: string, name: string): Token[][] {
	return lowlight.registered(name) ? tokenLines(lowlight.highlight(name, code) as unknown as Node) : code.split('\n').map((text) => [{ text }]);
}
