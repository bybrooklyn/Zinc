import { expect, mock, test } from 'bun:test';
import { blocked, hostOf, question } from '../src/lib/components/app/notebook/ask.ts';
import { isWeb, items, line } from '../src/lib/components/app/notebook/entries.ts';
import { applyTool } from '../src/lib/components/app/zinc/steps/apply.ts';
import type { ToolStep } from '../src/lib/types/database.d.ts';

const url = 'https://www.pishop.us/s?q=pi&k=v';
const asked = () => {
	const t: ToolStep[] = [];
	applyTool(t, { type: 'tool_approval', id: 'f', name: 'fetch_url', args: { url } }, 0, 1);
	return t;
};

test('a page that waits: its host and whole address, two answers', () => {
	const q = question(asked()[0]);
	expect(q).toMatchObject({ title: 'Open www.pishop.us?', address: url, yes: 'Open', no: "Don't open" });
	expect(q.always).toBeUndefined();
	expect(line(asked()).what).toBe('Wants to open www.pishop.us');
});

test('the host is the one zn would go to', () => {
	expect(hostOf('https://a.example\\@evil.example/x')).toBe('evil.example');
	expect(hostOf('https://Me:x@A.Example.:8080/p')).toBe('a.example');
	expect(hostOf('https://pаypal.com/')).toStartWith('xn--');
	expect(question({ id: 'x', name: 'fetch_url', args: { url: 'https://a.example/\u202egpj' } }).address).toBe('https://a.example/\\u202egpj');
});

test('open, then an ordinary step; refused, it says so', () => {
	const t = asked();
	applyTool(t, { type: 'tool_start', id: 'f', args: { url } }, 0, 2);
	applyTool(t, { type: 'tool_end', id: 'f', ok: true }, 0, 3);
	expect(line(t).what).toBe('Read pishop.us');
	const no = asked();
	applyTool(no, { type: 'tool_end', id: 'f', ok: false, summary: 'Blocked (tainted turn)' }, 0, 2);
	expect(line(no)).toMatchObject({ what: "Didn't open www.pishop.us", failed: false });
	expect(items('', undefined, no, '').length).toBe(1);
});

test('the events played again, as after a reload, ask again', () => {
	expect(line(asked())).toMatchObject({ what: 'Wants to open www.pishop.us', live: true });
});

test('other tools ask in plain words', () => {
	const of = (name: string) => question({ id: 'x', name, args: {} });
	expect(of('mcp__git__git_log').title).toBe('Let git do “git log”?');
	expect(of('run_code').always).toBe('Always allow in this chat');
	expect(of('some_new_tool').title).toBe('Allow some new tool?');
	expect(of('web_search').always).toBeUndefined();
});

test('why it asks, and only the longer yes zn can keep', () => {
	const ask = (name: string, reason?: string, scope?: string) => question({ id: 'a', name, args: { url: 'https://example.com/a', code: 'ls' }, waiting: true, reason, scope });
	expect(ask('fetch_url', 'untrusted_text', 'site_in_chat')).toMatchObject({ why: "This address didn't come from you or from a search.", note: 'A yes holds for this site in this chat.', always: undefined });
	expect(ask('run_code', 'untrusted_text', 'once')).toMatchObject({ why: 'Zinc read text from the web before this, so it asks first.', always: undefined, note: undefined });
	expect(ask('run_code', 'holds_key', 'once').why).toBe('The address or command seems to contain a key or password.');
	expect(ask('run_code', 'manual_mode', 'tool_in_chat')).toMatchObject({ always: 'Always allow in this chat' });
	expect(ask('run_code', 'manual_mode', 'tool_in_chat').why).toBeUndefined();
	// an older zn sends neither
	expect(ask('run_code').always).toBe('Always allow in this chat');
	expect(ask('fetch_url').note).toBe('A yes holds for this site in this chat.');
});

test('a stream with nothing running just ends', async () => {
	// where the server is comes from the app's settings, which need the app around them
	mock.module('../src/lib/utils/api-headers.ts', () => ({ getAuthHeaders: () => ({}) }));
	mock.module('../src/lib/utils/server-config.ts', () => ({ serverUrl: (p: string) => `http://test${p}` }));
	const { stream } = await import('../src/lib/services/zn.service.ts');
	const real = globalThis.fetch;
	globalThis.fetch = (async () => new Response(null, { status: 204 })) as unknown as typeof fetch;
	try {
		let events = 0;
		await stream('/zinc/conversations/x/stream', undefined, () => events++, new AbortController().signal);
		expect(events).toBe(0);
	} finally {
		globalThis.fetch = real;
	}
});

test('a link zn would not open is a quiet line with its reason', () => {
	const t = (name: string, reason: string) => ({ id: 'a', name, ok: false, summary: 'Not opened', reason, args: { url: 'https://www.example.com/a?d=1', query: 'x' } });
	expect(line([t('fetch_url', 'carries_text')])).toMatchObject({ what: 'Did not open www.example.com', failed: false, live: false });
	expect(line([t('web_search', 'unsure')]).what).toBe('Did not search the web');
	expect(blocked(t('fetch_url', 'holds_key'))).toBe('The address looked like it holds a key.');
	expect(isWeb(t('fetch_url', 'unsure'))).toBe(false);
	// a page that only failed to load is not one zn kept shut
	expect(blocked({ id: 'b', name: 'fetch_url', ok: false, summary: 'HTTP 404' })).toBeUndefined();
});
