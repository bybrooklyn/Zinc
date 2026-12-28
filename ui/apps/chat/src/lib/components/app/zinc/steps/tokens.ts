// lowlight's tree as tokens per line, so code is drawn as text nodes and never as HTML.
export interface Token {
	text: string;
	cls?: string;
}
export interface Node {
	type: string;
	value?: string;
	properties?: { className?: unknown };
	children?: Node[];
}

export function tokenLines(root: Node): Token[][] {
	const out: Token[][] = [[]];
	const walk = (n: Node, cls?: string) => {
		if (n.type === 'text') {
			n.value!.split('\n').forEach((text, i) => {
				if (i) out.push([]);
				if (text) out.at(-1)!.push({ text, cls });
			});
			return;
		}
		const own = n.properties?.className;
		const next = Array.isArray(own) && own.length ? own.join(' ') : cls;
		for (const c of n.children ?? []) walk(c, next);
	};
	walk(root);
	return out;
}
