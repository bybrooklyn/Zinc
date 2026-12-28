// A unified diff as rows, long unchanged stretches folded.
export type DiffRow =
	| { type: 'add' | 'del' | 'ctx'; text: string; old?: number; new?: number }
	| { type: 'gap'; text: string }
	| { type: 'fold'; rows: DiffRow[] };

export function parseDiff(diff: string): DiffRow[] {
	const out: DiffRow[] = [];
	let a = 0;
	let b = 0;
	let inHunk = false;
	for (const line of diff.replace(/\n$/, '').split('\n')) {
		const h = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/.exec(line);
		if (h) {
			const next = Number(h[2]);
			if (next > 1 && next > b) out.push({ type: 'gap', text: `${next - Math.max(b, 1)} unchanged lines` });
			a = Number(h[1]);
			b = next;
			inHunk = true;
		} else if (!inHunk) continue;
		else if (line.startsWith('+')) out.push({ type: 'add', text: line.slice(1), new: b++ });
		else if (line.startsWith('-')) out.push({ type: 'del', text: line.slice(1), old: a++ });
		else if (line.startsWith(' ') || line === '') out.push({ type: 'ctx', text: line.slice(1), old: a++, new: b++ });
		else if (!line.startsWith('\\')) out.push({ type: 'gap', text: line }); // the server's own cut note
	}
	return out;
}

export function foldContext(rows: DiffRow[], keep = 3): DiffRow[] {
	const out: DiffRow[] = [];
	for (let i = 0; i < rows.length; ) {
		let j = i;
		while (j < rows.length && rows[j].type === 'ctx') j++;
		if (j === i) {
			out.push(rows[i++]);
			continue;
		}
		// nothing to lead into at the top or after lines the hunk left out
		const head = i === 0 || rows[i - 1].type === 'gap' ? 0 : keep;
		const tail = j === rows.length ? 0 : keep;
		if (j - i > head + tail + 1) {
			out.push(...rows.slice(i, i + head), { type: 'fold', rows: rows.slice(i + head, j - tail) }, ...rows.slice(j - tail, j));
		} else out.push(...rows.slice(i, j));
		i = j;
	}
	return out;
}
