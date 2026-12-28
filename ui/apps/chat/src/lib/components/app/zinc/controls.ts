// How long Zinc thinks: the four choices beside the field.
export const LEVELS = [
	{ level: 'au', value: 'auto', label: 'Zinc decides', hint: 'As much as the question needs' },
	{ level: 'no', value: 'off', label: 'Off', hint: 'Answers right away' },
	{ level: 'me', value: 'medium', label: 'Medium', hint: 'For most work' },
	{ level: 'hi', value: 'xhigh', label: 'Very high', hint: 'For hard problems, takes longer' }
] as const;
export type Level = (typeof LEVELS)[number]['level'];

/** the choice a stored setting stands for; the two steps the old slider also had join a neighbour */
export function levelOf(c: Record<string, unknown>): Level {
	const t = c.zincThinking;
	if (t === 'off') return 'no';
	if (t === 'low' || t === 'medium') return 'me';
	return t === 'high' || t === 'xhigh' ? 'hi' : 'au';
}
