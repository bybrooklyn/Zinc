import { notices } from '#lib/components/app/notebook/notices.svelte.ts';
import { HTTP_STATUS } from '#lib/constants/index.ts';
import { ApiError, json, lostLink } from '#lib/services/zn.service.ts';

const LOADING_RETRY_INTERVAL_MS = 1000;

class ServerStore {
	asksForApiKey = $state<boolean | null>(null);
	error = $state<string | null>(null);
	loading = $state(false);
	/** the context window, from /props */
	nCtx = $state<number | null>(null);
	status = $state<number | null>(null);
	private retryTimer: ReturnType<typeof setTimeout> | null = null;

	async fetch(): Promise<void> {
		if (this.retryTimer) clearTimeout(this.retryTimer);
		this.retryTimer = null;
		try {
			const p = await json<{ n_ctx?: number; default_generation_settings?: { n_ctx?: number } }>('/props');
			this.nCtx = p.n_ctx ?? p.default_generation_settings?.n_ctx ?? null;
			this.error = null;
			this.status = null;
			this.asksForApiKey = false;
			notices.clear('server');
		} catch (e) {
			this.error = e instanceof Error ? e.message : String(e);
			this.status = e instanceof ApiError ? e.status : null;
			this.asksForApiKey =
				this.status === HTTP_STATUS.UNAUTHORIZED || this.status === HTTP_STATUS.FORBIDDEN;
			if (this.status === HTTP_STATUS.SERVICE_UNAVAILABLE)
				this.retryTimer = setTimeout(() => void this.fetch(), LOADING_RETRY_INTERVAL_MS);
			this.tell();
		}
	}

	/** the line above the field; a refused key has its own page */
	private tell(): void {
		const s = this.status;
		// no answer, or only a proxy's: link.ts says it and looks again until Zinc is back
		if (s === null || s === 502 || s === 504) return lostLink();
		if (this.asksForApiKey) return;
		const text = s === HTTP_STATUS.SERVICE_UNAVAILABLE ? 'Zinc is starting…' : 'Zinc answered with an error.';
		notices.say({ key: 'server', text, detail: this.error ?? undefined, stays: true, action: { label: 'Try again', run: () => void this.fetch() } });
	}
}

export const serverStore = new ServerStore();
