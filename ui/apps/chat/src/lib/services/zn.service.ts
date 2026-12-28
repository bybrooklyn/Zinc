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

/** who is told that Zinc did not answer (notebook/link-page.ts) */
// a call can fail before anybody listens (the first ones of a load): that is told afterwards
let missed = false;
let lost = () => void (missed = true);
export const onLost = (f: () => unknown) => {
	lost = () => void f();
	if (missed) lost();
	missed = false;
};
export const lostLink = () => lost();

/** any answer of its own is alive, a refused key too; a proxy's 502 is not */
export const alive = () =>
	fetch(serverUrl('/health'), { headers: getAuthHeaders(), signal: AbortSignal.timeout(5000) }).then((r) => r.status < 502, () => false);

export async function call(path: string, init: RequestInit = {}): Promise<Response> {
	const headers = { ...getAuthHeaders(), ...(init.headers as Record<string, string>) };
	let res: Response;
	try {
		res = await fetch(serverUrl(path), { ...init, headers });
	} catch (e) {
		if (e instanceof TypeError) lost();
		throw e;
	}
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
		return -1; // no answer at all
	}
}

/** how long a reply may be silent before Zinc is asked whether it is still there */
export const SILENT_MS = 8000;

/** POST (or GET without a body) and call `on(event, data)` for each SSE frame. False: the reply
 *  broke off before its end */
export async function stream(
	path: string,
	body: unknown,
	on: (event: string, data: unknown) => void,
	signal: AbortSignal
): Promise<boolean> {
	const init: RequestInit = body === undefined ? { signal } : { body: JSON.stringify(body), headers: { 'Content-Type': 'application/json', 'X-Zinc-Think': 'auto' }, method: 'POST', signal };
	const res = await call(path, init);
	// nothing is running
	if (res.status === 204) return true;
	const reader = res.body!.pipeThrough(new TextDecoderStream()).getReader();
	let buf = '';
	let event = 'message';
	let data = '';
	let heard = Date.now();
	// a line can stay open with nothing behind it: twice no answer, and it is given up
	let missed = 0;
	const watch = setInterval(async () => {
		if (Date.now() - heard < SILENT_MS) return void (missed = 0);
		if (await alive()) missed = 0;
		else if (++missed > 1) void reader.cancel().catch(() => {});
	}, SILENT_MS / 2);
	try {
		for (;;) {
			const { done, value } = await reader.read();
			if (done) return false;
			heard = Date.now();
			buf += value;
			let nl: number;
			while ((nl = buf.indexOf('\n')) >= 0) {
				const line = buf.slice(0, nl).replace(/\r$/, '');
				buf = buf.slice(nl + 1);
				if (line.startsWith('event:')) event = line.slice(6).trim();
				else if (line.startsWith('data:')) data += (data ? '\n' : '') + line.slice(5).trimStart();
				else if (line === '' && data) {
					if (data === '[DONE]') return true;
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
	} finally {
		clearInterval(watch);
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
