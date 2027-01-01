// The microphone button's own logic: when a browser may record at all, what a missing
// sherpa-onnx-offline or model is called, and where the words land in the box (in the draft,
// never sent). The recording itself is DictateButton.svelte; speech to text is Zn's
// (src/server/asr.zig), never the browser's or a cloud service's.

export const INSECURE_MSG =
	'The microphone needs a secure page: open this chat over https or on localhost. On your own computer over Tailscale, tailscale serve gives it an https address.';
export const NO_RECORDER_MSG = 'This browser cannot record audio (no MediaRecorder), so the microphone button cannot be used.';
export const NOTHING_HEARD_MSG = 'Nothing was heard in that recording.';
export const TOO_LONG_MSG = 'That recording is too long. Split it into shorter pieces and record again.';
export const UNREACHABLE_MSG = 'Could not reach Zinc to turn speech into text.';

/** https, or a localhost name: the pages a browser lets use the microphone. */
export function isSecureHost(protocol: string, hostname: string): boolean {
	if (protocol === 'https:') return true;
	const h = hostname.toLowerCase();
	return h === 'localhost' || h === '::1' || h === '[::1]' || h.startsWith('127.');
}

/** Why the microphone cannot be used here, in plain words, or null when it can. */
export function micGate(o: { protocol: string; hostname: string; secureContext?: boolean; hasRecorder: boolean }): string | null {
	if (!(o.secureContext ?? isSecureHost(o.protocol, o.hostname))) return INSECURE_MSG;
	if (!o.hasRecorder) return NO_RECORDER_MSG;
	return null;
}

const MISSING_MESSAGES: Record<string, string> = {
	'sherpa-onnx-offline':
		'Speech to text is not set up on this computer: install sherpa-onnx so sherpa-onnx-offline is on the PATH, then restart Zinc.',
	'asr-model':
		'Speech to text is not set up on this computer: set ZINC_ASR_MODEL to the folder holding a Parakeet model (encoder.int8.onnx, decoder.int8.onnx, joiner.int8.onnx, tokens.txt) on this computer, then restart Zinc. Zinc never downloads it.',
	ffmpeg: 'Speech to text is not set up on this computer: install ffmpeg (it turns the recording into 16 kHz WAV), then restart Zinc.'
};

/** What a missing piece is called, when the server sent no words of its own. */
export function missingMessage(missing: unknown): string {
	return (typeof missing === 'string' && MISSING_MESSAGES[missing]) || 'Speech to text is not set up on this computer.';
}

export interface DictateStatus {
	available: boolean;
	missing?: unknown;
	message?: unknown;
}

/** The note a status answer leaves, or null when speech to text can run. */
export function statusMessage(s: DictateStatus): string | null {
	if (s.available) return null;
	const own = typeof s.message === 'string' ? s.message.trim() : '';
	return own || missingMessage(s.missing);
}

/** The words in the box after the draft: read back, checked, edited; never sent by this. */
export function appendDictated(draft: string, text: string): string {
	const t = text.trim();
	if (!t) return draft;
	if (!draft.trim()) return t;
	return /\s$/.test(draft) ? draft + t : `${draft} ${t}`;
}

/** Recording types to ask for, best first ('' is the browser's own choice). */
export const RECORDER_TYPES = ['audio/webm;codecs=opus', 'audio/webm', 'audio/ogg;codecs=opus', 'audio/ogg', 'audio/mp4', 'audio/mpeg', ''];

/** The first type the browser can record, or '' when none is named as supported. */
export function pickRecorderType(supported: (t: string) => boolean): string {
	for (const t of RECORDER_TYPES) if (!t || supported(t)) return t;
	return '';
}

/** The server's own words for a failed answer, shaped as Zn shapes its errors. */
export function errorText(body: unknown, fallback: string): string {
	if (body && typeof body === 'object') {
		const b = body as { error?: unknown; message?: unknown };
		if (b.error && typeof b.error === 'object') {
			const m = (b.error as { message?: unknown }).message;
			if (typeof m === 'string' && m.trim()) return m;
		}
		if (typeof b.error === 'string' && b.error.trim()) return b.error;
		if (typeof b.message === 'string' && b.message.trim()) return b.message;
	}
	return fallback;
}
