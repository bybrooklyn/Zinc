
import type { Element, Root } from 'hast';
import type { Plugin, Transformer } from 'unified';
import { visit } from 'unist-util-visit';

const MATH_CLASSES = ['language-math', 'math-inline', 'math-display'];

let katexLoading: Promise<Transformer<Root>> | undefined;
let katexTransformer: Transformer<Root> | undefined;

function hasMath(tree: Root): boolean {
	let found = false;

	visit(tree, 'element', (node: Element) => {
		const className = node.properties?.className;
		if (Array.isArray(className) && className.some((c) => MATH_CLASSES.includes(String(c)))) {
			found = true;
			return false;
		}
	});

	return found;
}

// synchronous when there is no math or KaTeX has loaded, so only the first message with math
// waits for it, and every other one renders in the same pass as before
export const rehypeLazyKatex: Plugin<[], Root> = () => {
	return (tree, file) => {
		if (!hasMath(tree)) return;
		// rehype-katex changes the tree in place
		if (katexTransformer) {
			katexTransformer(tree, file, () => {});
			return;
		}
		// its style comes with it: nothing of KaTeX is loaded before the first formula
		katexLoading ??= Promise.all([import('rehype-katex'), import('katex/dist/katex.min.css')]).then(([{ default: rehypeKatex }]) => {
			katexTransformer = rehypeKatex() as Transformer<Root>;
			return katexTransformer;
		});
		return katexLoading.then((transform) => {
			transform(tree, file, () => {});
		});
	};
};
