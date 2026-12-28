/** the files as a folder tree's rows: a folder once, before what is in it */
export interface Row {
	name: string;
	depth: number;
	/** unset for a folder */
	path?: string;
}

export function treeRows(paths: string[]): Row[] {
	const parts = paths.map((path) => ({ path, at: path.split('/').filter(Boolean) })).filter((p) => p.at.length);
	// folders before files, each by name
	parts.sort((a, b) => {
		for (let i = 0; ; i++) {
			const fa = i === a.at.length - 1;
			const fb = i === b.at.length - 1;
			if (fa !== fb) return fa ? 1 : -1;
			const by = a.at[i].localeCompare(b.at[i]);
			if (by || fa) return by;
		}
	});
	const out: Row[] = [];
	let last: string[] = [];
	for (const { path, at } of parts) {
		let same = 0;
		while (same < at.length - 1 && at[same] === last[same]) same++;
		for (let d = same; d < at.length - 1; d++) out.push({ name: at[d], depth: d });
		out.push({ name: at.at(-1)!, depth: at.length - 1, path });
		last = at.slice(0, -1);
	}
	return out;
}
