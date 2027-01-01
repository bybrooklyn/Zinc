import { AttachmentType } from '#lib/enums/index.ts';
import type { DatabaseMessageExtra, DatabaseMessageExtraImageFile } from '#lib/types/database.js';
import { safeHref } from '#lib/utils/safe-url.ts';
import type { Element, Root as HastRoot } from 'hast';
import { visit } from 'unist-util-visit';

// An <img> loads as soon as it renders, so model output must not name an external
// host (a fetched page can steer the model to leak chat text in the URL). Only a
// matched attachment or tool file, data:image/*, blob:, or a same-origin path stays
// an image; anything else becomes a link the reader has to click.
function isAllowedImageSrc(src: string): boolean {
	// browsers drop leading spaces/controls and tabs/newlines before the scheme
	// eslint-disable-next-line no-control-regex
	const clean = src.replace(/[\u0000- ]/g, '');
	if (!clean) return false;
	if (/^data:image\//i.test(clean) || /^blob:/i.test(clean)) return true;
	if (/^[a-z][a-z0-9+.-]*:/i.test(clean)) return false;
	return !/^[/\\]{2}/.test(clean); // one leading /, or relative; never //
}

/** A file a tool wrote in this conversation's workspace (a step's `files`): its name as
 * the tool reported it, and the url zn serves it at. */
export interface WorkspaceFile {
	name: string;
	url: string;
}

/** A name as the model writes it against one as reported: `./`, a leading `/`, subfolders
 * and `%20` all spell the same file. `..` stays, so nothing matches outside the workspace. */
function normName(name: string): string {
	const raw = name.trim().split(/[?#]/)[0];
	let v = raw;
	try {
		v = decodeURIComponent(raw);
	} catch {
		// a malformed %: keep the name as written
	}
	return v
		.replace(/\\/g, '/')
		.split('/')
		.filter((s) => s !== '' && s !== '.')
		.join('/');
}

/** A relative src (no scheme, no `//host`), with browsers' leading junk stripped. */
function isRelativeSrc(src: string): boolean {
	// eslint-disable-next-line no-control-regex
	const clean = src.replace(/[\u0000- ]/g, '');
	return !/^[a-z][a-z0-9+.-]*:/i.test(clean) && !/^[/\\]{2}/.test(clean);
}

/** The served url with each segment encoded, so a name with a space or `#` stays one path. */
function encodeUrl(url: string): string {
	return url
		.split('/')
		.map((seg) => {
			try {
				return encodeURIComponent(decodeURIComponent(seg));
			} catch {
				return encodeURIComponent(seg);
			}
		})
		.join('/');
}

function hostOf(src: string): string | null {
	try {
		return new URL(src.startsWith('//') ? `https:${src}` : src).host || null;
	} catch {
		return null;
	}
}

/** A tool file's url as zn serves workspace files, in this conversation when one is named:
 * a crafted import cannot point the name at another chat's files or an outside host. */
function servedHere(url: string, conversation?: string): boolean {
	if (!isAllowedImageSrc(url)) return false;
	const prefix = conversation ? `/zinc/files/w/${conversation}/` : '/zinc/files/w/';
	return url.startsWith(prefix) && url.length > prefix.length;
}

export function rehypeResolveAttachmentImages(options: {
	attachments?: DatabaseMessageExtra[];
	/** this conversation's workspace files (a reply's tool files); null: none known */
	files?: WorkspaceFile[];
	/** the conversation the files belong to; a file url outside it never resolves */
	conversation?: string;
}) {
	return (tree: HastRoot) => {
		visit(tree, 'element', (node, index, parent) => {
			if (node.tagName !== 'img' || !node.properties?.src) return;
			const src = String(node.properties.src);
			const wanted = normName(src);
			const attachment = wanted
				? options.attachments?.find(
						(a): a is DatabaseMessageExtraImageFile =>
							a.type === AttachmentType.IMAGE && normName(a.name) === wanted
					)
				: undefined;
			if (attachment?.base64Url) node.properties.src = attachment.base64Url;
			else {
				// a name a tool in this conversation produced (`![plot](chart.png)`): the file's
				// own served url, never a guessed path an outside host could be smuggled through
				const file =
					wanted && isRelativeSrc(src)
						? options.files?.find((f) => normName(f.name) === wanted && servedHere(f.url, options.conversation))
						: undefined;
				if (file) node.properties.src = encodeUrl(file.url);
				else if (!isAllowedImageSrc(src)) {
					if (!parent || index === undefined) return;
					const href = safeHref(src);
					const alt = typeof node.properties.alt === 'string' ? node.properties.alt.trim() : '';
					const link: Element = {
						type: 'element',
						tagName: 'a',
						properties: {
							...(href ? { href } : {}),
							target: '_blank',
							rel: ['noopener', 'noreferrer']
						},
						children: [{ type: 'text', value: alt || hostOf(src) || src }]
					};
					parent.children[index] = link;
					return;
				}
			}
			node.properties.referrerPolicy = 'no-referrer';
		});
	};
}
