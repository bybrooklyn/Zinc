// ZInC: a horizontal xychart as the vertical chart of the same numbers, for a renderer that
// will not draw it sideways: the head loses "horizontal" and the x/y axis lines swap names.
// Null when the source is no horizontal xychart.
export function asVertical(source: string): string | null {
	const lines = source.split('\n');
	let turned = false;
	const out = lines.map((l) => {
		if (/^\s*xychart-beta\s+horizontal(?=[\s;]|$)/i.test(l)) {
			turned = true;
			return l.replace(/\s+horizontal(?=[\s;]|$)/i, '');
		}
		const axis = /^(\s*)(x|y)(-axis\b.*)$/i.exec(l);
		if (!axis) return l;
		return `${axis[1]}${axis[2].toLowerCase() === 'x' ? 'y' : 'x'}${axis[3]}`;
	});
	return turned ? out.join('\n') : null;
}
