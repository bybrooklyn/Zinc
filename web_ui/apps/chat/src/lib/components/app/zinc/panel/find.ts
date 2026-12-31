/** the lines (from 0) that hold the words, whatever their case */
export function findLines(text: string, query: string): number[] {
	const q = query.toLowerCase();
	if (!q) return [];
	return text.split('\n').flatMap((line, i) => (line.toLowerCase().includes(q) ? [i] : []));
}
