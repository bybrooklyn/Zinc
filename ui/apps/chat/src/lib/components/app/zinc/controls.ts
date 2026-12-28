// What Zinc may do and how long it thinks, and the one word the composer's button says.
export const GROUPS = [
	{ key: 'web', config: 'zincMayWeb', label: 'Search the web', short: 'web' },
	{ key: 'code', config: 'zincMayCode', label: 'Run code', short: 'code' },
	{ key: 'files', config: 'zincMayFiles', label: 'Change files', short: 'files' },
	{ key: 'apps', config: 'zincMayApps', label: 'Use connected apps', short: 'apps' }
] as const;
export type Group = (typeof GROUPS)[number]['key'];

/** the slider's stops */
export const LEVELS = [
	{ value: 'off', label: 'Off' },
	{ value: 'low', label: 'Low' },
	{ value: 'medium', label: 'Medium' },
	{ value: 'high', label: 'High' },
	{ value: 'xhigh', label: 'Very high' }
] as const;

type Config = Record<string, unknown>;

export function may(c: Config): Record<Group, boolean> {
	return Object.fromEntries(GROUPS.map((g) => [g.key, c.zincTools !== false && c[g.config] !== false])) as Record<Group, boolean>;
}

export function setMay(c: Config, group: Group, on: boolean): Config {
	const next = { ...may(c), [group]: on };
	return { ...Object.fromEntries(GROUPS.map((g) => [g.config, next[g.key]])), zincTools: Object.values(next).some(Boolean) };
}

/** what differs from normal, or "Auto" */
export function word(c: Config, tools = true): string {
	const out: string[] = [];
	const allowed = may(c);
	if (tools) {
		if (!Object.values(allowed).some(Boolean)) out.push('No tools');
		else {
			for (const g of GROUPS) if (!allowed[g.key]) out.push(`No ${g.short}`);
			if (c.zincToolMode === 'manual') out.push('Asks first');
		}
	}
	const level = LEVELS.find((l) => l.value === c.zincThinking);
	if (level) out.push(level.value === 'off' ? 'No thinking' : `Thinks: ${level.label.toLowerCase()}`);
	if (!out.length) return 'Auto';
	return out.length > 2 ? `${out[0]} +${out.length - 1}` : out.join(', ');
}
