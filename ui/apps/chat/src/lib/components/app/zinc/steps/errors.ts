// One plain sentence for what went wrong; the server's own words only behind a click.
export interface Trouble {
	text: string;
	detail?: string;
}

const KNOWN: [RegExp, string][] = [
	[/invalid reasoning_effort/i, 'The server does not know the chosen thinking level. Pick another level and try again.'],
	[/api key|unauthorized|^HTTP 401/i, 'Zinc asked for an API key and did not accept this one.'],
	[/failed to fetch|networkerror|load failed|network error/i, 'The connection to Zinc was lost.'],
	[/context (is )?(too (large|long)|length)|exceeds? the context|ContextTooL/i, 'This chat has grown longer than Zinc can read at once. Start a new chat.'],
	[/already (running|being answered)|turn is running|^HTTP 409/i, 'Another reply is still running in this chat.'],
	[/loading|shutting down|busy|^HTTP 50[234]/i, 'Zinc is busy or still starting. Try again in a moment.'],
	[/out of memory|OutOfMemory|VRAM/i, 'Zinc ran out of memory on this reply.']
];

export function trouble(message: string): Trouble {
	const known = KNOWN.find(([re]) => re.test(message));
	return { text: known ? known[1] : 'Zinc could not finish this reply.', detail: message };
}
