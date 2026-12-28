// How long each reply thought, while this page saw it: the margin says "Thought for 3 s".
const since = new Map<string, number>();
const took = new Map<string, number>();

export function thinkingSince(id: string): number {
	let at = since.get(id);
	if (at === undefined) since.set(id, (at = Date.now()));
	return at;
}

/** ends the running count, if there is one */
export function thoughtFor(id: string): number | undefined {
	const at = since.get(id);
	if (at !== undefined) {
		since.delete(id);
		took.set(id, Date.now() - at);
	}
	return took.get(id);
}

const worked = new Map<string, number>();
/** how long the work before the answer took: seen live once, or zn's total */
export function workedFor(id: string, live: number | undefined, total: number | undefined): number | undefined {
	if (total !== undefined) return total;
	if (live !== undefined && live >= 0 && !worked.has(id)) worked.set(id, live);
	return worked.get(id);
}
