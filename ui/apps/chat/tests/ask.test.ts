import { expect, test } from 'bun:test';
import { hostOf, question } from '../src/lib/components/app/notebook/ask.ts';
import { items, line } from '../src/lib/components/app/notebook/entries.ts';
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
