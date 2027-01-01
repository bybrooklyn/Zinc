import {
	INSECURE_MSG,
	NO_RECORDER_MSG,
	appendDictated,
	errorText,
	isSecureHost,
	micGate,
	missingMessage,
	pickRecorderType,
	statusMessage
} from '../src/lib/components/app/zinc/dictate.ts';
import { expect, test } from 'bun:test';

test('the microphone is for https and localhost pages only', () => {
	expect(isSecureHost('https:', 'box.tail1234.ts.net')).toBe(true);
	expect(isSecureHost('http:', 'localhost')).toBe(true);
	expect(isSecureHost('http:', '127.0.0.1')).toBe(true);
	expect(isSecureHost('http:', '[::1]')).toBe(true);
	expect(isSecureHost('http:', 'box.tail1234.ts.net')).toBe(false);
	expect(isSecureHost('http:', '192.168.1.5')).toBe(false);
});

test('the gate says so on the button: insecure page, then no recorder', () => {
	const open = { protocol: 'http:', hostname: 'box.tail1234.ts.net', hasRecorder: true };
	expect(micGate(open)).toBe(INSECURE_MSG);
	expect(micGate({ ...open, secureContext: true })).toBeNull();
	expect(micGate({ protocol: 'https:', hostname: 'box.tail1234.ts.net', hasRecorder: false })).toBe(NO_RECORDER_MSG);
	expect(micGate({ protocol: 'https:', hostname: 'box.tail1234.ts.net', hasRecorder: true })).toBeNull();
	// a secure-IP page the browser itself calls secure counts, recorder or not
	expect(micGate({ protocol: 'http:', hostname: 'localhost', secureContext: true, hasRecorder: true })).toBeNull();
});

test('words land in the draft, kept apart, and nothing arrives empty', () => {
	expect(appendDictated('', 'hello there')).toBe('hello there');
	expect(appendDictated('hello', 'there')).toBe('hello there');
	expect(appendDictated('hello ', 'there')).toBe('hello there');
	expect(appendDictated('hello\n', 'there')).toBe('hello\nthere');
	expect(appendDictated('hello', '  there  ')).toBe('hello there');
	expect(appendDictated('hello', '')).toBe('hello');
	expect(appendDictated('hello', '   ')).toBe('hello');
});

test('a status names what to install, in plain words', () => {
	expect(statusMessage({ available: true })).toBeNull();
	expect(statusMessage({ available: false, message: 'install sherpa-onnx' })).toBe('install sherpa-onnx');
	expect(missingMessage('sherpa-onnx-offline')).toContain('install sherpa-onnx');
	expect(missingMessage('sherpa-onnx-offline')).toContain('sherpa-onnx-offline is on the PATH');
	expect(missingMessage('asr-model')).toContain('ZINC_ASR_MODEL');
	expect(missingMessage('asr-model')).toContain('never downloads');
	expect(missingMessage('ffmpeg')).toContain('install ffmpeg');
	expect(missingMessage('ffmpeg')).toContain('16 kHz WAV');
	expect(statusMessage({ available: false, missing: 'asr-model' })).toContain('ZINC_ASR_MODEL');
	expect(statusMessage({ available: false })).toContain('not set up');
});

test('the recording type is the first the browser can make', () => {
	expect(pickRecorderType(() => true)).toBe('audio/webm;codecs=opus');
	expect(pickRecorderType((t) => t === 'audio/mp4')).toBe('audio/mp4');
	expect(pickRecorderType(() => false)).toBe('');
});

test('the server’s own error words are what is shown', () => {
	expect(errorText({ error: { message: 'no speech model here' } }, 'fallback')).toBe('no speech model here');
	expect(errorText({ error: 'plainly refused' }, 'fallback')).toBe('plainly refused');
	expect(errorText({ message: 'shown too' }, 'fallback')).toBe('shown too');
	expect(errorText({ error: { message: '' } }, 'fallback')).toBe('fallback');
	expect(errorText(null, 'fallback')).toBe('fallback');
	expect(errorText('nope', 'fallback')).toBe('fallback');
});
