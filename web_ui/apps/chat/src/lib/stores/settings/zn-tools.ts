// zn's saved tools switch is the user's: an ordinary save never names `enabled`
export const toolsSave = (mode: unknown) => ({ mode: mode === 'manual' ? ('manual' as const) : ('auto' as const) });
/** only the "Turn on" button sends this */
export const TOOLS_ON = { tools: { enabled: true } };
