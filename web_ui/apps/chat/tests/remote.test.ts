import { answerFor, answersFor, applyEvent, argsHint, isCode, remoteBase, replay, type Item, type Pick } from '../src/lib/components/app/remote/remote.ts';
import { expect, test } from 'bun:test';

const evs = [
	{ type: 'zinc.user', line: 'hello chat' },
	{ type: 'message_start' },
	{ type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } },
	{ type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'plan ' } },
	{ type: 'content_block_start', index: 1, content_block: { type: 'text', text: '' } },
	{ type: 'content_block_delta', index: 1, delta: { type: 'text_delta', text: 'Doing it.' } },
	{ type: 'content_block_stop', index: 1 },
	{ type: 'message_stop' },
	{ type: 'zinc.tool_start', line: 'Running ls' },
	{ type: 'zinc.tool_end', call: 'run_command', line: 'Ran ls', show: 'a.txt\n', ok: true, ms: 12 }
];

test('events replay in order: words, thinking, then one step with its end', () => {
	const items = replay(evs);
	expect(items.map((i) => i.kind)).toEqual(['user', 'assistant', 'step']);
	expect(items[0]).toMatchObject({ text: 'hello chat' });
	const a = items[1] as Extract<Item, { kind: 'assistant' }>;
	expect(a.done).toBe(true);
	expect(a.blocks).toEqual([
		{ kind: 'thinking', text: 'plan ' },
		{ kind: 'text', text: 'Doing it.' }
	]);
	expect(items[2]).toMatchObject({ text: 'Ran ls', state: 'ok', ms: 12, show: 'a.txt\n' });
});

test('a snapshot that starts mid-reply still draws what followed', () => {
	const items = replay(evs.slice(3));
	expect(items[0]).toMatchObject({ kind: 'assistant' });
	expect((items[0] as Extract<Item, { kind: 'assistant' }>).blocks[0]).toMatchObject({ kind: 'thinking', text: 'plan ' });
});

test('a tool call block keeps its name and arguments', () => {
	const items: Item[] = [];
	applyEvent(items, { type: 'message_start' });
	applyEvent(items, { type: 'content_block_start', index: 0, content_block: { type: 'tool_use', id: 't1', name: 'write_file', input: {} } });
	applyEvent(items, { type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: '{"path":"a.txt"}' } });
	const a = items[0] as Extract<Item, { kind: 'assistant' }>;
	expect(a.blocks[0]).toMatchObject({ kind: 'tool', name: 'write_file', args: '{"path":"a.txt"}' });
	expect(argsHint('{"path":"a.txt"}')).toBe('a.txt');
	expect(argsHint('not json')).toBe('');
});

test('notes, errors, a diff and an answered ask', () => {
	const items = replay([
		{ type: 'zinc.note', line: 'a note' },
		{ type: 'zinc.error', line: 'bad' },
		{ type: 'zinc.diff', what: 'Run ls', diff: '-old\n+new' },
		{ type: 'zinc.ask', id: 3, kind: 'permission', tool: 'run_command', question: { text: 'Run this?' } },
		{ type: 'zinc.answered', id: 3, answer: 'allow' },
		{ type: 'zinc.stop' }
	]);
	expect(items.map((i) => i.kind)).toEqual(['note', 'note', 'diff', 'ask', 'stopped']);
	expect(items[1]).toMatchObject({ error: true });
	expect(items[3]).toMatchObject({ label: 'Permission', text: 'Run this?', answered: 'allow' });
});

test('a secret answer is never more than a hidden answer in the transcript', () => {
	const items = replay([
		{ type: 'zinc.ask', id: 1, kind: 'questions', questions: [{ text: 'The key?' }] },
		{ type: 'zinc.answered', id: 1, answers: [''] }
	]);
	expect(items[0]).toMatchObject({ answered: 'a hidden answer' });
});

test('answers are the panel\'s own words, and an open question answers nothing', () => {
	const one = { text: 'Which?', choices: [{ label: 'Yes' }, { label: 'No' }], other: 'Say something else' };
	const pick = (p: Partial<Pick>): Pick => ({ choices: [], typed: '', blank: false, ...p });
	expect(answerFor(one, pick({ choices: [0] }))).toBe('Yes');
	expect(answerFor(one, pick({ typed: 'maybe Tuesday' }))).toBe('maybe Tuesday');
	expect(answerFor(one, pick({}))).toBeNull();
	const many = { text: 'Pick', many: true, choices: [{ label: 'Tests' }, { label: 'Docs' }], other: 'Other' };
	expect(answerFor(many, pick({ choices: [0, 1], typed: 'Fun' }))).toBe('Tests, Docs, Fun');
	expect(answerFor(many, pick({ typed: 'Fun' }))).toBe('Fun');
	const blank = { text: 'Words', choices: [], other: 'Type', blank: true };
	expect(answerFor(blank, pick({ blank: true }))).toBe('');
	expect(answersFor([one, many], [pick({ choices: [1] }), pick({ choices: [0] })])).toEqual(['No', 'Tests']);
	expect(answersFor([one], [pick({})])).toBeNull();
});

test('the API base is /remote, or the host chat page\'s own prefix', () => {
	expect(remoteBase('/remote')).toBe('/remote');
	expect(remoteBase('/remote/')).toBe('/remote');
	expect(remoteBase('/s/abc123/remote')).toBe('/s/abc123/remote');
	expect(remoteBase('/s/abc123/remote/')).toBe('/s/abc123/remote');
	expect(remoteBase('/chat/abc')).toBe('/remote');
	expect(remoteBase('/')).toBe('/remote');
});

test('the sign-in code is six digits and nothing else', () => {
	expect(isCode('123456')).toBe(true);
	expect(isCode('12345')).toBe(false);
	expect(isCode('12345a')).toBe(false);
	expect(isCode(' 123456')).toBe(false);
});
