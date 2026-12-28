// ZInC: zn's HTTP API (docs/29): JSON calls with the API key, and the SSE reader.
import { getAuthHeaders } from '#lib/utils/api-headers.ts';
import { serverUrl } from '#lib/utils/server-config.ts';

export class ApiError extends Error {
	constructor(
		public status: number,
		message: string
	) {
		super(message);
	}
}

export async function call(path: string, init: RequestInit = {}): Promise<Response> {
	const headers = { ...getAuthHeaders(), ...(init.headers as Record<string, string>) };
	const res = await fetch(serverUrl(path), { ...init, headers });
	if (!res.ok) {
		const body = await res.json().catch(() => null);
		throw new ApiError(res.status, body?.error?.message ?? body?.error ?? `HTTP ${res.status}`);
	}
	return res;
}

export async function json<T>(path: string, method = 'GET', body?: unknown): Promise<T> {
	const init: RequestInit = { method };
	if (body !== undefined) {
		init.body = JSON.stringify(body);
		init.headers = { 'Content-Type': 'application/json' };
	}
	const res = await call(path, init);
	return res.status === 204 ? (undefined as T) : ((await res.json()) as T);
}

/** the status zn answers `path` with; 0 when it is not JSON (an old zn sends the UI's page) */
export async function probe(path: string): Promise<number> {
	try {
		const res = await fetch(serverUrl(path), { headers: getAuthHeaders() });
		if (!res.ok) return res.status;
		return (res.headers.get('content-type') ?? '').includes('json') ? 200 : 0;
	} catch {
		return 0;
	}
}

/** POST (or GET without a body) and call `on(event, data)` for each SSE frame */
export async function stream(
	path: string,
	body: unknown,
	on: (event: string, data: unknown) => void,
	signal: AbortSignal
): Promise<void> {
	const init: RequestInit = body === undefined ? { signal } : { body: JSON.stringify(body), headers: { 'Content-Type': 'application/json', 'X-Zinc-Think': 'auto' }, method: 'POST', signal };
	const res = await call(path, init);
	// nothing is running
	if (res.status === 204) return;
	const reader = res.body!.pipeThrough(new TextDecoderStream()).getReader();
	let buf = '';
	let event = 'message';
	let data = '';
	for (;;) {
		const { done, value } = await reader.read();
		if (done) return;
		buf += value;
		let nl: number;
		while ((nl = buf.indexOf('\n')) >= 0) {
			const line = buf.slice(0, nl).replace(/\r$/, '');
			buf = buf.slice(nl + 1);
			if (line.startsWith('event:')) event = line.slice(6).trim();
			else if (line.startsWith('data:')) data += (data ? '\n' : '') + line.slice(5).trimStart();
			else if (line === '' && data) {
				if (data === '[DONE]') return;
				let parsed: unknown;
				try {
					parsed = JSON.parse(data);
				} catch {
					parsed = undefined; // a ping
				}
				if (parsed !== undefined) on(event, parsed);
				event = 'message';
				data = '';
			}
		}
	}
}

export function saveBlob(blob: Blob, name: string) {
	const a = document.createElement('a');
	a.href = URL.createObjectURL(blob);
	a.download = name;
	a.click();
	setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}

/** save a fetched file under `name` */
export async function download(path: string, name: string) {
	saveBlob(await (await call(path)).blob(), name);
}
