import { news } from '../src/lib/components/app/notebook/entries.ts';
import { changedAt } from '../src/lib/components/app/zinc/steps/files.ts';
import { outputTokens } from '../src/lib/components/app/zinc/steps/out.ts';
import { items, line } from '../src/lib/components/app/notebook/entries.ts';
import { expect, test } from 'bun:test';
import { applyTool } from '../src/lib/components/app/zinc/steps/apply.ts';
import { next } from '../src/lib/components/app/zinc/steps/activity.ts';
import { cited, mark } from '../src/lib/components/app/zinc/steps/cites.ts';
import { cutWhy, stripNote } from '../src/lib/components/app/zinc/steps/cut.ts';
import { trouble } from '../src/lib/components/app/zinc/steps/errors.ts';
import { filesOf, mainFile } from '../src/lib/components/app/zinc/steps/files.ts';
import { heredocs } from '../src/lib/components/app/zinc/steps/heredoc.ts';
import { duration, foldLine, label, present, rows } from '../src/lib/components/app/zinc/steps/labels.ts';
import { Lines } from '../src/lib/components/app/zinc/steps/lines.ts';
import { parseRun } from '../src/lib/components/app/zinc/steps/result.ts';
import { segments } from '../src/lib/components/app/zinc/steps/timeline.ts';
import { tokenLines } from '../src/lib/components/app/zinc/steps/tokens.ts';
import { webLabel, webLine } from '../src/lib/components/app/zinc/steps/web.ts';
import { levelOf } from '../src/lib/components/app/zinc/controls.ts';
import type { DatabaseMessage, ToolStep } from '../src/lib/types/database.d.ts';

const step = (o: Partial<ToolStep> & { name: string }): ToolStep => ({ id: o.id ?? o.name, ok: true, ...o });
const shape = (s: ReturnType<typeof segments>) => s.map((x) => (x.kind === 'text' ? x.text : x.steps.map((t) => t.id).join('+')));

test('live steps stand where they happened', () => {
	const tools: ToolStep[] = [];
	applyTool(tools, { type: 'tool_writing', id: 'a', name: 'run_code' }, 4, 0);
	applyTool(tools, { type: 'tool_start', id: 'a', name: 'run_code' }, 4, 0);
	applyTool(tools, { type: 'tool_start', id: 'b', name: 'run_code' }, 8, 0);
	expect(shape(segments('One.Two.Done.', undefined, tools))).toEqual(['One.', 'a', 'Two.', 'b', 'Done.']);
});

test('stored steps go by their part count', () => {
	const tools = [step({ id: 'a', name: 'x', after: 1 }), step({ id: 'b', name: 'x', after: 1 }), step({ id: 'c', name: 'x', after: 2 })];
	expect(shape(segments('One.Two.Done.', ['One.', 'Two.', 'Done.'], tools))).toEqual(['One.', 'a+b', 'Two.', 'c', 'Done.']);
	expect(shape(segments('text', ['text'], [step({ id: 'a', name: 'x', after: 0 })]))).toEqual(['a', 'text']);
});

test('an old chat: steps first, the parts as paragraphs', () => {
	expect(shape(segments('One.Two.', ['One.', 'Two.'], [step({ id: 'a', name: 'x' })]))).toEqual(['a', 'One.\n\nTwo.']);
});

test('a stored reply with a blank line between its parts keeps the order', () => {
	const tools = [step({ id: 'a', name: 'x', after: 1 }), step({ id: 'b', name: 'x', after: 2 })];
	expect(shape(segments('One.\n\nTwo.\n\nDone.', ['One.', 'Two.', 'Done.'], tools))).toEqual(['One.', 'a', 'Two.', 'b', 'Done.']);
});

test('a reply stored by 1.2: joined parts, steps with no count', () => {
	const tools = [step({ id: 'a', name: 'web_search' })];
	expect(shape(segments('Looking.Found it.', ['Looking.', 'Found it.'], tools))).toEqual(['a', 'Looking.\n\nFound it.']);
	expect(shape(segments('Found it.', undefined, tools))).toEqual(['a', 'Found it.']);
});

test('parts join with a paragraph break when no step is between', () => {
	expect(shape(segments('One.Two.', ['One.', 'Two.'], []))).toEqual(['One.\n\nTwo.']);
});

test('events: writing grows, output gathers, drop says why', () => {
	const t: ToolStep[] = [];
	applyTool(t, { type: 'tool_writing', id: 'w', name: 'write_file' }, 0, 1);
	applyTool(t, { type: 'tool_writing', id: 'w', field: 'content', delta: 'a\n' }, 0, 2);
	applyTool(t, { type: 'tool_writing', id: 'w', field: 'content', delta: 'b' }, 0, 3);
	expect(t[0].input?.content).toBe('a\nb');
	applyTool(t, { type: 'tool_start', id: 'w', args: { path: 'x' } }, 9, 4);
	applyTool(t, { type: 'tool_progress', output: '1\n' }, 9, 5);
	applyTool(t, { type: 'tool_progress', id: 'w', output: '2\n' }, 9, 6);
	expect(t[0]).toMatchObject({ output: '1\n2\n', writing: false, at: 0 });
	applyTool(t, { type: 'tool_drop', id: 'w', reason: 'Stopped' }, 9, 7);
	expect(t[0]).toMatchObject({ dropped: 'Stopped', ok: false });
});

test('labels are words, never the exit line', () => {
	expect(label(step({ name: 'run_code', summary: 'Exit 0 in 120 ms' }))).toBe('Ran a command');
	expect(label(step({ name: 'run_code', description: 'Checked Rust', summary: 'Exit 0 in 1 ms' }))).toBe('Checked Rust');
	expect(label(step({ name: 'run_code', ok: false, description: 'Built it', summary: 'Exit 2 in 56 ms' }))).toBe('Built it: failed (exit code 2)');
	expect(label(step({ name: 'run_code', ok: false, summary: 'Not run (step limit)' }))).toBe('Running a command: not run (step limit)');
	expect(duration(245_000)).toBe('4 min 5 s');
	expect(foldLine([step({ name: 'run_code' }), step({ name: 'run_code', ok: false, summary: 'Exit 1 in 1 ms' }), step({ name: 'fetch_url', ok: false })], 245_000)).toBe('3 steps, 1 failed, 4 min 5 s');
});

test('searches and pages are one line, a shut page a quiet one', () => {
	const s = [
		step({ id: '1', name: 'web_search', args: { query: 'AI research news' } }),
		step({ id: '2', name: 'fetch_url', args: { url: 'https://www.cnn.com/a' } }),
		step({ id: '3', name: 'fetch_url', ok: false, summary: 'HTTP 403', args: { url: 'https://science.org/x' } }),
		step({ id: '4', name: 'fetch_url', args: { url: 'https://a.org/' } }),
		step({ id: '5', name: 'fetch_url', args: { url: 'https://b.org/' } })
	];
	expect(rows(s).map((r) => r.kind)).toEqual(['web']);
	expect(webLabel(s)).toBe('Searched for AI research news, read cnn.com and 2 more');
	expect(webLine(s[2])).toBe('could not open science.org (it blocks programs)');
	expect(webLine(step({ name: 'fetch_url', ok: false, summary: 'HttpHeadersOversize', args: { url: 'https://c.org' } }))).not.toContain('Oversize');
});

test('citations: from 1, a site mark, unknown numbers dropped, code left alone', () => {
	const src = [
		{ n: 24, title: 'Breakthrough "of" the year', url: 'https://www.science.org/a' },
		{ n: 33, title: 'Proof', url: 'https://nature.com/b' },
		{ n: 35, title: 'Unused', url: 'https://x.org/' }
	];
	const text = 'Named [33] [24]. Again [24]. Ghost [99]. `a[1]` and v[2].';
	expect(cited(text, src).map((s) => s.url)).toEqual(['https://nature.com/b', 'https://www.science.org/a']);
	const out = mark(text, src);
	// two sources of one sentence are one badge, held to the word before it
	expect(out).toContain('Named\u00a0[nature.com +1](https://nature.com/b "Source: Proof · nature.com; ');
	expect(out).toContain('Again\u00a0[science.org](');
	expect(out).not.toContain('[99]');
	expect(out).toContain('`a[1]` and v[2].');
});

test('a run result read back', () => {
	const r = parseRun('stdout:\nwritten: 5\n\nstderr:\nwarn\nexit code 2\nnew or changed workspace files (shown to the user): a/b');
	expect(r).toEqual({ stdout: 'written: 5', stderr: 'warn', exit: 2, notes: [] });
	expect(parseRun('stdout:\nlive').stdout).toBe('live');
});

test('here-documents are files', () => {
	const r = heredocs("mkdir -p a && cat > a/m.rs <<'EOF'\nfn main() {}\nEOF\nwc -l a/m.rs");
	expect(r.files).toEqual([{ path: 'a/m.rs', content: 'fn main() {}', append: false }]);
	expect(r.rest).toBe('mkdir -p a\nwc -l a/m.rs');
	expect(heredocs('cat <<EOF >> log.txt\nx').files).toEqual([{ path: 'log.txt', content: 'x', append: true }]);
	expect(heredocs('tee -a n.md <<-END\n\thi\n\tEND').files[0]).toEqual({ path: 'n.md', content: 'hi', append: true });
	expect(heredocs('python3 - <<EOF\nprint(1)\nEOF').files).toEqual([]);
});


test('lines grow without starting over', () => {
	const l = new Lines();
	expect(l.sync('a\nb')).toBe(2);
	expect(l.sync('a\nbc\n')).toBe(2);
	expect(l.lines.slice(0, 2)).toEqual(['a', 'bc']);
	expect(l.sync('z')).toBe(1);
});

test('tokens split at newlines and keep their class', () => {
	const t = tokenLines({ type: 'root', children: [{ type: 'element', properties: { className: ['hljs-comment'] }, children: [{ type: 'text', value: '/* a\nb */' }] }] });
	expect(t).toEqual([[{ text: '/* a', cls: 'hljs-comment' }], [{ text: 'b */', cls: 'hljs-comment' }]]);
});

test('cut replies and errors', () => {
	const note = '\n\n[Stopped: the step limit was reached before this tool call ran. Say continue to go on.]';
	expect(stripNote('Hi' + note, ['Hi', note])).toEqual({ content: 'Hi', parts: ['Hi', ''], why: 'Stopped at the step limit.' });
	expect(cutWhy({ content: 'x', timings: { truncated: true } } as DatabaseMessage)).toContain('length limit');
	expect(trouble('invalid reasoning_effort').text).toContain('thinking level');
	expect(trouble('weird thing')).toEqual({ text: 'Zinc could not finish this reply.', detail: 'weird thing' });
});

test('the same work keeps its clock', () => {
	const a = next(null, 'thinking', 1);
	expect(next(a, 'thinking', 9)).toBe(a);
	expect(next(a, 'running', 9).since).toBe(9);
});

test('files of a chat', () => {
	const f = filesOf([step({ name: 'write_file', args: { path: 'a.rs', content: 'x\ny\n' } }), step({ id: 'e', name: 'edit_file', args: { path: 'a.rs' } })], 'c1');
	expect(f).toEqual([{ path: 'a.rs', content: undefined, writing: false, tool: true, at: 2, added: undefined, url: '/zinc/files/w/c1/a.rs' }]);
});

test('the bulb shows the stored thinking', () => {
	expect(['auto', 'off', 'low', 'medium', 'high', 'xhigh', undefined].map((t) => levelOf({ zincThinking: t }))).toEqual(['au', 'no', 'me', 'me', 'hi', 'hi', 'au']);
});

test('a running step is said in the present', () => {
	expect(present('Wrote the program')).toBe('Writing the program');
	expect(present('Created the Cargo manifest')).toBe('Creating the Cargo manifest');
	expect(present('Fixed how links are copied')).toBe('Fixing how links are copied');
	expect(present('cargo build')).toBe('cargo build');
	expect(label(step({ name: 'run_code', ok: undefined, description: 'Built the binary' }))).toBe('Building the binary');
});

test('a cut reply says who cut it', () => {
	const m = (timings: object) => ({ content: 'Half', timings }) as Parameters<typeof cutWhy>[0];
	expect(cutWhy(m({ stopped: true }))).toBe('Stopped.');
	expect(cutWhy(m({ stopped: true, shutdown: true }))).toBe('Stopped: Zinc was shut down.');
});

test('a cut reply carries the tool loop\'s reason, not a guess from its flags', () => {
	const m = (timings: object) => ({ content: 'Fetching in parallel.', timings }) as Parameters<typeof cutWhy>[0];
	expect(cutWhy(m({ truncated: true, cut: 'context_full' }))).toContain('no longer fits the context');
	expect(cutWhy(m({ truncated: true, cut: 'step_limit' }))).toBe('Stopped at the step limit.');
	expect(cutWhy(m({ cut: 'looped' }))).toBe('Stopped: the reply was repeating itself.');
	expect(cutWhy(m({ cut: 'repeated' }))).toContain('same call kept giving');
	expect(cutWhy(m({ cut: 'answer_now' }))).toContain('Answer now');
	expect(cutWhy(m({ cut: 'shutdown' }))).toBe('Stopped: Zinc was shut down.');
	// an unknown tag (a newer zn) falls back to what the flags say; a stored error name is trouble()'s words
	expect(cutWhy(m({ truncated: true, cut: 'from_the_future' }))).toContain('length limit');
	expect(cutWhy(m({ error: 'ContextTooLong' }))).toContain('longer than Zinc can read');
});

test("the panel's main file is the one with the most written", () => {
	const write = (path: string, content: string) => step({ id: path, name: 'write_file', args: { path, content }, ok: true });
	expect(mainFile(filesOf([write('wc.py', 'a\nb\nc\n'), write('hello.txt', 'hi\n')]))).toBe('wc.py');
	expect(mainFile([])).toBeUndefined();
});

test('a finished step does not keep a present description', () => {
	const step = { id: 'a', name: 'write_file', args: { path: 'src/main.rs' }, description: 'Writing src/main.rs', ok: true, file: { path: 'src/main.rs', added: 218, removed: 0, lines: 218 } };
	expect(line([step as never], true).what).toBe('Wrote 218 lines to src/main.rs');
	expect(line([{ ...step, done: 'Saved the program' } as never], true).what).toBe('Wrote 218 lines to src/main.rs');
});

test('a thought has no line: it goes with the step after it, the last before the answer', () => {
	const tools = [step({ id: 'a', name: 'run_code', at: 4, thoughtAt: 2 }), step({ id: 'b', name: 'run_code', at: 8, thoughtAt: 4 })];
	const out = items('One.Two.Done.', undefined, tools, 'xxyyzz');
	expect(out.map((e) => (e.kind === 'step' ? `${e.key}:${e.thought}` : `${e.kind}:${e.text}`))).toEqual(['text:One.', 'a:xx', 'text:Two.', 'b:yy', 'thought:zz', 'text:Done.']);
});

test('a file step reads one way, a failed step keeps its words and is marked', () => {
	const file = (o: object) => step({ name: 'write_file', args: { path: 'a.rs', content: 'x\ny\n' }, description: 'Created the manifest', ...o });
	expect(line([file({ ok: true })]).what).toBe('Wrote 2 lines to a.rs');
	expect(line([file({ ok: undefined, writing: true })]).what).toBe('Writing 3 lines to a.rs');
	expect(line([file({ name: 'edit_file', ok: true, file: { path: 'a.rs', added: 182, removed: 37 } })]).what).toBe('Changed a.rs, 182 added, 37 removed');
	expect(line([file({ ok: false })])).toMatchObject({ what: 'Writing a.rs', note: 'did not work', path: 'a.rs' });
	const run = line([step({ name: 'run_code', description: 'Rebuilt it', ok: false, summary: 'Exit 101 in 4 s' })]);
	expect(run).toMatchObject({ what: 'Rebuilt it', note: 'did not work' });
});

test('a thought that only looks ahead or repeats is not shown', () => {
	expect(news("Next, I'll build it in the sandbox and test it.", '')).toBe(false);
	expect(news('The binary copies symlinks correctly.', 'The binary copies symlinks correctly now.')).toBe(false);
	expect(news('Windows refuses a symlink without developer mode. Now I will test it.', 'It builds.')).toBe(true);
});

test('where a diff first changes', () => {
	expect(changedAt('--- a\n+++ b\n@@ -10,4 +12,5 @@\n one\n two\n-old\n+new')).toBe(13);
	expect(changedAt('')).toBeUndefined();
});

test('output colours: the program\'s own, else errors, warnings and places; no escape is shown', () => {
	const [own, err, warn, plain] = outputTokens(['\x1b[1;31merror\x1b[0m: no', 'error[E0308]: at src/main.rs:12:5', 'warning: unused\r', 'ok \x1b]0;t\x07done\x1b[K']);
	expect(own).toEqual([{ text: 'error', cls: 'nb-o-err' }, { text: ': no', cls: undefined }]);
	expect(err).toEqual([{ text: 'error[E0308]: at ', cls: 'nb-o-err' }, { text: 'src/main.rs:12:5', cls: 'nb-o-file' }]);
	expect(warn[0].cls).toBe('nb-o-warn');
	expect(plain.map((t) => t.text).join('')).toBe('ok done');
});
