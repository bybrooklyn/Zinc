// How long Zinc thinks, and the few words the composer's button says when that is not normal.
/** the slider's stops */
export const LEVELS = [
	{ value: 'off', label: 'Off' },
	{ value: 'low', label: 'Low' },
	{ value: 'medium', label: 'Medium' },
	{ value: 'high', label: 'High' },
	{ value: 'xhigh', label: 'Very high' }
] as const;

/** what differs from normal, or "Auto" */
export function word(c: Record<string, unknown>): string {
	const level = LEVELS.find((l) => l.value === c.zincThinking);
	if (!level) return 'Auto';
	return level.value === 'off' ? 'No thinking' : `Thinks: ${level.label.toLowerCase()}`;
}
