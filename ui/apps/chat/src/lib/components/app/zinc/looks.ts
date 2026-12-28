// The three looks: the same parts, their own tokens and arrangement (styles/looks.css).
export const LOOKS = [
	{ value: 'notebook', label: 'Notebook' },
	{ value: 'workbench', label: 'Workbench' },
	{ value: 'midnight', label: 'Midnight' }
] as const;

export type Look = (typeof LOOKS)[number]['value'];

export const lookOf = (config: Record<string, unknown>): Look => LOOKS.find((l) => l.value === config.zincLook)?.value ?? 'notebook';
