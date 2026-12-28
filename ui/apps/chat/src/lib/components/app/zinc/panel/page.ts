// An HTML file shown as a page. It runs in a frame that is nobody's: no access to this page, its
// keys or cookies, and nothing from the network. The chat's own files it names are put inside it.

export const isPage = (path: string) => /\.html?$/i.test(path);

/** `ref` as a path among the chat's files, seen from the file at `from`; undefined: elsewhere */
export function local(from: string, ref: string): string | undefined {
	if (!ref || /^([a-z][a-z0-9+.-]*:|\/\/|#|\?)/i.test(ref)) return undefined;
	const clean = ref.split(/[?#]/)[0];
	const out = clean.startsWith('/') ? [] : from.split('/').slice(0, -1);
	for (const part of clean.split('/')) {
		if (part === '..') {
			if (!out.pop()) return undefined;
		} else if (part && part !== '.') out.push(part);
	}
	try {
		return decodeURIComponent(out.join('/')) || undefined;
	} catch {
		return out.join('/');
	}
}

export const POLICY = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; form-action 'none'";

const dataUrl = (b: Blob) =>
	new Promise<string>((done) => {
		const r = new FileReader();
		r.onload = () => done(String(r.result));
		r.readAsDataURL(b);
	});
const TYPES: Record<string, string> = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', svg: 'image/svg+xml' };

export async function buildPage(path: string, html: string, read: (path: string) => Promise<Blob | undefined>): Promise<string> {
	// parsing runs nothing; only the sandboxed frame does
	const doc = new DOMParser().parseFromString(html, 'text/html');
	const each = (selector: string, attr: string, put: (el: Element, file: Blob, name: string) => Promise<void>) =>
		Promise.all(
			[...doc.querySelectorAll(selector)].map(async (el) => {
				const name = local(path, el.getAttribute(attr) ?? '');
				const file = name ? await read(name).catch(() => undefined) : undefined;
				if (file) await put(el, file, name!);
			})
		);
	await Promise.all([
		each('link[rel~="stylesheet"][href]', 'href', async (el, file) => {
			const style = doc.createElement('style');
			style.textContent = await file.text();
			el.replaceWith(style);
		}),
		each('script[src]', 'src', async (el, file) => {
			el.removeAttribute('src');
			el.textContent = (await file.text()).replace(/<\/script/gi, '<\\/script');
		}),
		each('img[src]', 'src', async (el, file, name) => {
			const type = TYPES[name.split('.').pop()!.toLowerCase()];
			if (type) el.setAttribute('src', await dataUrl(new Blob([file], { type })));
		})
	]);
	const meta = doc.createElement('meta');
	meta.httpEquiv = 'Content-Security-Policy';
	meta.content = POLICY;
	doc.head.prepend(meta);
	return `<!doctype html>\n${doc.documentElement.outerHTML}`;
}
