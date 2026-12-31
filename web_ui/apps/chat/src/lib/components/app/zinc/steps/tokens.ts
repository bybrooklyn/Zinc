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
		let next = Array.isArray(own) && own.length ? own.join(' ') : cls;
		// Rust's variants read as built-in names, not as calls
		const only = n.children?.length === 1 ? n.children[0].value : undefined;
		if (only === 'Ok' || only === 'Err' || only === 'Some' || only === 'None') next = 'hljs-built_in';
		for (const c of n.children ?? []) walk(c, next);
	};
	walk(root);
	return out;
}
