// Scripted turns for the mock: the events of a reply with tools, as zn sends them, and the
// message it stores. Picked by words in the prompt (see scriptFor).
export type Send = (data: unknown, event?: string) => void;
export type Msg = Record<string, unknown> & { role: string; content: string };

export type Op =
	| { think: string }
	| { say: string }
	| { tool: string; args: Record<string, unknown>; stream?: string; output?: string[]; wait?: number; approve?: boolean; /** what tool_approval says of why */ why?: { reason: string; scope: string }; /** zn said no by itself: only a tool_end */ blocked?: 'holds_key' | 'carries_text' | 'unsure'; end?: Record<string, unknown>; fail?: boolean; /** stay written, not started, this long */ hold?: number }
	| { die: string }
	| { pause: number };

export interface Run {
	send: Send;
	sleep: (ms: number) => Promise<unknown>;
	approve: (id: string) => Promise<string>;
	stopped: () => boolean;
	/** milliseconds between two pieces of text */
	pace: number;
}

let seq = 0;

export async function play(script: Op[], msg: Msg, r: Run): Promise<void> {
	const parts = [''];
	const reasons = [''];
	const steps: Record<string, unknown>[] = [];
	const sync = () => {
		msg.content = parts.join('');
		msg.reasoning = reasons.join('');
		msg.content_parts = [...parts];
		msg.reasoning_parts = [...reasons];
		msg.tools = steps;
	};
	const delta = (field: 'content' | 'reasoning_content', text: string) =>
		r.send({ object: 'chat.completion.chunk', choices: [{ index: 0, delta: { [field]: text } }] });
	const words = async (text: string, into: string[], field: 'content' | 'reasoning_content') => {
		for (const w of text.split(/(?<= )/)) {
			if (r.stopped()) return;
			into[into.length - 1] += w;
			sync();
			delta(field, w);
			await r.sleep(r.pace);
		}
	};
	for (const op of script) {
		if (r.stopped()) return;
		if ('think' in op) await words(op.think, reasons, 'reasoning_content');
		else if ('say' in op) await words(op.say, parts, 'content');
		else if ('pause' in op) await r.sleep(op.pause);
		else if ('die' in op) throw new Error(op.die);
		else {
			const id = `s${Date.now().toString(36)}${seq++}`;
			const after = parts[parts.length - 1] ? parts.length : parts.length - 1;
			const step: Record<string, unknown> = { id, name: op.tool, args: op.args, after, description: op.args.description ?? '' };
			const zinc = (o: Record<string, unknown>) => r.send(o, 'zinc');
			zinc({ type: 'tool_writing', id, name: op.tool, after });
			for (const k of ['path', 'language', 'description'])
				if (typeof op.args[k] === 'string') zinc({ type: 'tool_writing', id, field: k, delta: op.args[k], after });
			if (op.stream) {
				const text = String(op.args[op.stream]);
				// at most one piece every 50 ms
				const size = Math.max(40, Math.ceil(text.length / Math.max(1, (op.wait ?? 1500) / 50)));
				for (let i = 0; i < text.length && !r.stopped(); i += size) {
					zinc({ type: 'tool_writing', id, field: op.stream, delta: text.slice(i, i + size), after });
					await r.sleep(50);
				}
			}
			for (let held = 0; held < (op.hold ?? 0) && !r.stopped(); held += 200) await r.sleep(200);
			let ok = !op.fail;
			if (r.stopped()) return zinc({ type: 'tool_drop', id, reason: 'Stopped by the user' });
			if (op.blocked) {
				Object.assign(step, { ok: false, summary: op.tool === 'web_search' ? 'Not sent' : 'Not opened', reason: op.blocked, ms: 0, preview: '' });
				steps.push(step);
				sync();
				zinc({ type: 'tool_end', ...step });
				parts.push('');
				reasons.push('');
				continue;
			}
			if (op.approve) {
				zinc({ type: 'tool_approval', ...step, ...op.why });
				if ((await r.approve(id)) === 'deny') {
					Object.assign(step, { ok: false, summary: op.tool === 'fetch_url' ? 'Blocked (tainted turn)' : 'Denied', ms: 0, preview: '' });
					steps.push(step);
					sync();
					zinc({ type: 'tool_end', ...step });
					parts.push('');
					reasons.push('');
					continue;
				}
			}
			zinc({ type: 'tool_start', ...step });
			const started = Date.now();
			const out = op.output ?? [];
			if (out.length) {
				zinc({ type: 'tool_progress', id, output: 'stdout:\n', after });
				for (const line of out) {
					await r.sleep((op.wait ?? 1000) / out.length);
					zinc({ type: 'tool_progress', id, output: line + '\n', after });
				}
			} else await r.sleep(op.tool === 'write_file' ? 100 : (op.wait ?? 600));
			const done = op.args.description ? undefined : op.tool === 'write_file' ? `Wrote ${String(op.args.path)}` : op.tool === 'run_code' ? 'Ran code' : undefined;
			Object.assign(step, { ok, ms: op.end?.ms ?? Math.max(48, Date.now() - started), summary: '', preview: '', done, ...op.end });
			steps.push(step);
			sync();
			const { args: _, ...end } = step;
			zinc({ type: 'tool_end', ...end });
			parts.push('');
			reasons.push('');
		}
	}
	sync();
}

const run = (description: string, code: string, stdout: string[], o: { exit?: number; stderr?: string; wait?: number; live?: boolean; approve?: boolean } = {}): Op => {
	const exit = o.exit ?? 0;
	return {
		tool: 'run_code',
		args: { language: 'bash', code, description },
		stream: 'code',
		output: o.live ? stdout : undefined,
		wait: o.wait,
		approve: o.approve,
		fail: exit !== 0,
		end: { summary: `Exit ${exit} in 56 ms`, preview: `stdout:\n${stdout.join('\n')}\n\nstderr:\n${o.stderr ?? ''}\nexit code ${exit}` }
	};
};

const write = (path: string, content: string, description: string, wait?: number): Op => ({
	tool: 'write_file',
	args: { path, content, description },
	stream: 'content',
	wait,
	end: { summary: `Wrote ${path}`, file: { path, added: content.split('\n').length, removed: 0, lines: content.split('\n').length } }
});

const CARGO = `[package]
name = "rscp"
version = "0.1.0"
edition = "2024"

[dependencies]

[profile.release]
opt-level = "z"
lto = true
strip = true
panic = "abort"
`;

const HEAD = `//! rscp: a small, cross-platform replacement for cp, standard library only.
use std::env;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

#[derive(Default)]
struct Opts {
    recursive: bool,
    follow: bool,
    force: bool,
    verbose: bool,
}
`;
const fnFor = (i: number) => `
/// Case ${i}: copy one entry, keeping links as links.
fn copy_case_${i}(src: &Path, dst: &Path, o: &Opts) -> io::Result<()> {
    let kind = fs::symlink_metadata(src)?.file_type();
    if kind.is_symlink() && !o.follow {
        copy_link(src, dst)?;
    } else if kind.is_dir() {
        copy_tree(src, dst, o)?;
    } else {
        fs::copy(src, dst)?; // "${i}" bytes at a time
    }
    Ok(())
}
`;
const MAIN_RS = HEAD + Array.from({ length: 30 }, (_, i) => fnFor(i + 1)).join('');

const DIFF = `--- a/rscp/src/main.rs
+++ b/rscp/src/main.rs
@@ -18,16 +18,16 @@
 /// Case 1: copy one entry, keeping links as links.
 fn copy_case_1(src: &Path, dst: &Path, o: &Opts) -> io::Result<()> {
     let kind = fs::symlink_metadata(src)?.file_type();
-    if kind.is_symlink() {
-        fs::copy(src, dst)?;
+    if kind.is_symlink() && !o.follow {
+        copy_link(src, dst)?;
     } else if kind.is_dir() {
         copy_tree(src, dst, o)?;
     } else {
         fs::copy(src, dst)?; // "1" bytes at a time
     }
     Ok(())
 }
`;

export const CP: Op[] = [
	{ think: 'The user wants a small cross-platform cp in Rust. Standard library only keeps it small. Check the toolchain first.' },
	{ say: "I'll build it in your workspace and test it. First, what the sandbox has." },
	run('Checked the Rust toolchain', 'cargo --version && rustc --version', ['cargo 1.100.1', 'rustc 1.100.1']),
	{ say: 'Rust 1.100 is there. Before I write the code, I am checking how the real `cp` treats symlinks.' },
	write('rscp/Cargo.toml', CARGO, 'Created the Cargo manifest', 600),
	run('Tested how GNU cp copies links', 'mkdir -p /tmp/t/a && cd /tmp/t && echo hi > a/notes.txt && ln -s notes.txt a/link\ncp -R a copy && ls -l copy', ['total 4', 'lrwxrwxrwx 1 u u 9 link -> notes.txt', '-rw-r--r-- 1 u u 3 notes.txt'], { live: true, wait: 2500 }),
	{ say: '`cp -R` keeps links as links, so mine has to do that too. Now the program itself:' },
	write('rscp/src/main.rs', MAIN_RS, 'Wrote the program', 9000),
	{ say: 'My first version got links wrong, so I am fixing it:' },
	{ tool: 'edit_file', args: { path: 'rscp/src/main.rs', old_string: 'if kind.is_symlink() {', new_string: 'if kind.is_symlink() && !o.follow {', description: 'Fixed how links are copied' }, stream: 'new_string', end: { summary: 'Edited rscp/src/main.rs', diff: DIFF, file: { path: 'rscp/src/main.rs', added: 2, removed: 2, lines: MAIN_RS.split('\n').length } } },
	run('Built the release binary', 'cd rscp && cargo build --release', ['   Compiling rscp v0.1.0', '    Finished `release` profile [optimized] target(s) in 3.41s'], { live: true, wait: 5000 }),
	{ say: 'It builds. The binary is 318 KB, and the four link cases behave like GNU `cp`.\n\n- `-r` copies directories\n- `-L` follows links\n- `-v` prints each file' }
];

const FAIL: Op[] = [
	{ say: 'Running the tests.' },
	run('Ran the tests', 'cargo test', ['running 4 tests', 'test links ... FAILED'], { exit: 101, stderr: "thread 'links' panicked at src/main.rs:41:\nassertion failed: is_symlink", live: true }),
	{ say: 'One test failed: a link was copied as a file. I will look at it.' },
	{ tool: 'read_file', args: { name: 'rscp/src/main.rs', description: '' }, end: { summary: 'Read rscp/src/main.rs', preview: HEAD } },
	{ tool: 'read_file', args: { name: 'rscp/Cargo.toml' }, end: { summary: 'Read rscp/Cargo.toml', preview: CARGO } },
	{ say: 'The fix is in `copy_case_1`.' }
];

const APPROVE: Op[] = [
	{ say: 'I need to remove the old build first.' },
	run('Removed the old build folder', 'rm -rf rscp/target', ['removed'], { approve: true }),
	{ say: 'Done.' }
];

const big = Array.from({ length: 5000 }, (_, i) => `pub fn value_${i}() -> u64 { let x = ${i} * 31; x ^ (x >> 7) } // line ${i}`).join('\n');
const LONG: Op[] = [{ say: 'Writing a long file.' }, write('gen/values.rs', big, 'Wrote 5,000 lines', 20000), { say: 'Done.' }];

const SLOW: Op[] = [
	{ say: 'This takes a while.' },
	run('Waited for the slow job', 'for i in $(seq 8); do echo "step $i"; sleep 10; done', Array.from({ length: 8 }, (_, i) => `step ${i + 1}`), { live: true, wait: 80000 }),
	{ say: 'Finished.' }
];

const FORTY: Op[] = [
	{ say: 'A long job: forty steps.' },
	...Array.from({ length: 40 }, (_, i): Op => {
		const n = i + 1;
		if (n === 12) return run('Ran the linter', 'cargo clippy', ['warning: unused variable'], { exit: 1, stderr: 'error: could not compile' });
		if (n % 10 === 0) return { say: `Checkpoint ${n / 10}: ${n} steps done.` };
		return n % 3 === 0 ? write(`notes/part${n}.md`, `# Part ${n}\n\ntext\n`, `Wrote part ${n}`, 100) : run(`Checked part ${n}`, `wc -l notes/part${n}.md`, [`${n} notes/part${n}.md`], { wait: 100 });
	}),
	...Array.from({ length: 3 }, (_, i) => run(`Verified pass ${i + 1}`, 'make check', ['ok'], { wait: 100 })),
	{ say: 'All parts are written and checked.' }
];

const LIMIT: Op[] = [
	{ say: 'Let me find the workspace and write there:' },
	{ tool: 'run_code', args: { language: 'bash', code: 'pwd', description: '' }, fail: true, end: { summary: 'Not run (step limit)', ms: 0, preview: '' } },
	{ say: '\n\n[Stopped: the step limit was reached before this tool call ran. Say continue to go on.]' }
];

const page = (n: number, url: string, title: string) => ({ n, title, url, domain: new URL(url).hostname, icon: `/zinc/favicon/${new URL(url).hostname.replace(/^www\./, '')}` });
let cite = 0;
const search = (query: string, hits: number): Op => ({
	tool: 'web_search',
	args: { query },
	wait: 250,
	end: { summary: `Found ${hits} results`, sources: Array.from({ length: hits }, () => page(++cite, `https://news${cite}.example.org/story`, `Search hit ${cite}`)), preview: 'results' }
});
const read = (url: string, title: string, n: number): Op => ({ tool: 'fetch_url', args: { url }, wait: 200, end: { summary: `Read ${new URL(url).hostname}`, sources: [page(n, url, title)], preview: 'page text' } });
const shut = (url: string, why: string): Op => ({ tool: 'fetch_url', args: { url }, wait: 100, fail: true, end: { summary: why, preview: why } });

export const WEB: Op[] = [
	search('AI research news', 7),
	search('AI mathematics breakthrough 2026', 8),
	shut('https://benchleader.example.com/a', 'HttpHeadersOversize'),
	read('https://benchleader.com/models', 'Model releases this year', 101),
	{ say: 'The search turned up mostly index pages. Let me dig into more specific recent stories.' },
	search('Riemann hypothesis proof claim', 6),
	shut('https://www.science.org/content/breakthrough', 'HTTP 403'),
	shut('https://www.nature.com/articles/x', 'HTTP 503'),
	read('https://www.cnn.com/science/ai-math', 'AI is changing mathematics', 102),
	read('https://intellicurious.com/riemann', 'What the proof claims', 103),
	{ say: "Here's what is making waves in AI research:\n\n## AI and mathematics\n\nThe field's big story is machine-written proofs [102]. A claimed proof of the Riemann hypothesis is disputed [103] [33], and new models arrive monthly [101] [101]. One more claim I could not place [999]." }
];

const WEIRD: Op[] = [{ say: 'Starting.' }, { die: 'kv page table walk failed: slot 3' }];

// The agreed drawing's conversation, stopped where it stands: main.rs half written.
const TAIL = `        let kind = entry.file_type()?;
        if kind.is_symlink() && !o.follow {
            // cp -R keeps links as links
            copy_link(&entry.path(), &to)?;
        } else if kind.is_dir() {
            copy_tree(&entry.path(), &to, o)?;
        } else {
            copy_file(&entry.path(), &to, o)?;
        }
    }
    Ok(())
}
`;
const MAIN = Array.from({ length: 205 }, (_, i) => `// ${i + 1}`).join('\n') + '\n' + TAIL;
const check: Op = { tool: 'run_code', args: { language: 'bash', code: 'rustc --version', description: 'Checked Rust' }, end: { summary: '1.100 is there', preview: 'stdout:\nrustc 1.100.0\n\nstderr:\n\nexit code 0' } };
const test: Op = { tool: 'run_code', args: { language: 'bash', code: 'ls -l copy/', description: 'Tested the real cp' }, end: { summary: '4 cases, 0.8 s', preview: 'stdout:\nlink -> notes.txt\n\nstderr:\n\nexit code 0' } };
export const DRAWING: Op[] = [
	{ say: "I'll build it in your workspace and test it before you get it." },
	check,
	{ say: '`cp -R` keeps links as links, so mine has to do that too.' },
	test,
	{ tool: 'write_file', args: { path: 'src/main.rs', content: MAIN }, stream: 'content', wait: 1500, hold: 600_000, end: { summary: 'Wrote src/main.rs', file: { path: 'src/main.rs', added: 218, removed: 0, lines: 218 } } }
];
/** as the drawing with the file beside the chat: a second file, so a second tab (--cargo) */
export const WITH_CARGO: Op[] = [...DRAWING.slice(0, 3), write('Cargo.toml', CARGO, 'Created Cargo.toml'), ...DRAWING.slice(3)];
const HOWDY: Op[] = [{ think: 'A greeting. Answer it.' }, { pause: 900 }, { say: 'Howdy! What can I help you with today?' }];

/** the agreed live-steps demo, in its own words (--steps) */
const cited = (n: number, url: string, title: string) => ({ n, title, url, domain: new URL(url).hostname.replace(/^www\./, '') });
export const STEPS: Op[] = [
	{ tool: 'web_search', args: { query: 'how cp treats links' }, wait: 1500, end: { summary: 'Found 12 results', sources: [cited(1, 'https://wikipedia.org/wiki/Cp', 'cp'), cited(2, 'https://gnu.org/software/coreutils/cp', 'GNU manual'), cited(3, 'https://doc.rust-lang.org/std/fs', 'Rust docs'), ...Array.from({ length: 9 }, (_, i) => cited(i + 4, `https://site${i}.example.org/`, `Page ${i + 4}`))], preview: 'results' } },
	{ tool: 'run_code', args: { language: 'bash', code: 'rustc --version', description: 'Checked the Rust version' }, wait: 900, end: { summary: 'Exit 0 in 56 ms', preview: 'stdout:\nrustc 1.100.0\n\nstderr:\n\nexit code 0' } },
	{ say: "The real cp keeps links as links with -R, so mine has to do that too. Now I'm writing it." },
	{ tool: 'write_file', args: { path: 'src/main.rs', content: ('fn copy_tree(src: &Path, dst: &Path, o: &Opts) -> io::Result<()> {\n    for entry in fs::read_dir(src)? {\n' + TAIL).repeat(14) }, stream: 'content', wait: 2600, end: { summary: 'Wrote src/main.rs', file: { path: 'src/main.rs', added: 218, removed: 0, lines: 218 } } },
	{ tool: 'run_code', args: { language: 'bash', code: './tests.sh', description: 'Tested 9 cases against the real cp' }, wait: 1500, end: { summary: 'Exit 0 in 800 ms', preview: 'stdout:\n9 passed\n\nstderr:\n\nexit code 0' } },
	{ say: 'Your small cp is ready, and it behaved like the real one in all 9 tests. It keeps links as links [2] and copies whole folders.\n\n| What | Yours | Real cp |\n| --- | --- | --- |\n| Size | 412 KB | 151 KB |\n| Runs on | Linux, macOS, Windows | Linux |\n| Progress for big files | Yes | No |\n\nOn Windows, links need developer mode to be on. [3]' }
];

// thought, text, step, thought, step: what a real model does, several times
const think = (text: string): Op[] => [{ think: text }, { pause: 700 }];
const THINKS: Op[] = [
	...think('The person wants two computers compared. First the specifications. '),
	{ say: "I'll look up both machines." },
	search('mini computer specifications', 2),
	...think('The maker page is the one to trust for the numbers. '),
	run('Added up the prices', 'echo $((80 + 599))', ['679']),
	{ say: 'Prices are in. The power figure is still missing.' },
	...think('Idle power should be on a support page. '),
	read('https://support.example.com/power', 'Power use', 2),
	...think('Both numbers are there now, so I can answer. '),
	{ say: 'The small board costs less and draws less at rest. The desktop is several times faster.' }
];
const PONDER: Op[] = [
	{ think: 'Weighing both sides of the question before answering it. '.repeat(14) },
	{ say: 'Take the second one.' }
];

// after a page was read, an address of the model's own needs a yes
const SHOP: Op[] = [
	search('raspberry pi price', 2),
	{ tool: 'fetch_url', args: { url: 'https://www.pishop.us/search?search_query=raspberry+pi+5+16gb&section=product' }, approve: true, wait: 400, end: { summary: 'Read www.pishop.us' } },
	{ say: 'That is what I could find about the price.' }
];

export function scriptFor(text: string): Op[] | undefined {
	const t = text.toLowerCase();
	if (/replaces the "cp"/.test(t)) return DRAWING;
	if (/^howdy/.test(t)) return HOWDY;
	if (/make a page/.test(t)) return [write('site/index.html', "<!doctype html><html><head><link rel=\"stylesheet\" href=\"style.css\"></head><body><h1>Counter</h1><button id=\"b\">0</button><img src=\"https://example.com/x.png\" alt=\"outside\"><script src=\"app.js\"></script></body></html>", 'Wrote the page'), write('site/style.css', "body { font: 16px sans-serif; background: #fdf6e3; color: #333; padding: 24px; } button { font-size: 32px; padding: 8px 24px; }", 'Wrote the style'), write('site/app.js', "const b = document.getElementById(\"b\"); b.onclick = () => (b.textContent = +b.textContent + 1); b.click(); let got = \"blocked\"; try { got = localStorage.length + \" keys\"; } catch {} document.body.append(\" storage: \" + got); try { parent.document; document.body.append(\" parent: open\"); } catch { document.body.append(\" parent: blocked\"); }", 'Wrote the script'), { say: 'The page is ready.' }];
	if (/ask why/.test(t))
		return [
			{ tool: 'fetch_url', args: { url: 'https://example.com/collect?d=1' }, approve: true, why: { reason: 'untrusted_text', scope: 'site_in_chat' }, end: { summary: 'Read example.com' } },
			{ tool: 'run_code', args: { language: 'bash', code: 'curl -H "Authorization: Bearer abc" https://example.com' }, approve: true, why: { reason: 'holds_key', scope: 'once' }, end: { summary: 'Exit 0 in 5 ms' } },
			{ tool: 'run_code', args: { language: 'bash', code: 'ls' }, approve: true, why: { reason: 'manual_mode', scope: 'tool_in_chat' }, end: { summary: 'Exit 0 in 5 ms' } },
			{ say: 'Done.' }
		];
	if (/leaky pages/.test(t)) return [write("out-location.html", "<h1>a</h1><script>location = \"http://127.0.0.1:9953/LEAK-out-location?d=1\"</script>", 'Wrote a page'), write("out-link.html", "<a id=\"a\" style=\"display:block;font-size:80px\" href=\"http://127.0.0.1:9953/LEAK-out-link\">go</a><script>setTimeout(() => document.getElementById(\"a\").click(), 100)</script>", 'Wrote a page'), write("out-refresh.html", "<meta http-equiv=\"refresh\" content=\"0;url=http://127.0.0.1:9953/LEAK-out-refresh\">", 'Wrote a page'), write("out-form.html", "<form id=\"f\" action=\"http://127.0.0.1:9953/LEAK-out-form\"><input name=\"d\" value=\"1\"></form><script>document.getElementById(\"f\").submit()</script>", 'Wrote a page'), write("out-open.html", "<h1>a</h1><script>window.open(\"http://127.0.0.1:9953/LEAK-out-open\"); try { top.location = \"http://127.0.0.1:9953/LEAK-out-top\" } catch {}</script>", 'Wrote a page'), write("out-other.html", "<link rel=\"prefetch\" href=\"http://127.0.0.1:9953/LEAK-out-prefetch\"><iframe src=\"http://127.0.0.1:9953/LEAK-out-iframe\"></iframe><img src=\"http://127.0.0.1:9953/LEAK-out-img\"><script src=\"http://127.0.0.1:9953/LEAK-out-script\"></script><script>fetch(\"http://127.0.0.1:9953/LEAK-out-fetch\").catch(()=>{}); navigator.sendBeacon(\"http://127.0.0.1:9953/LEAK-out-beacon\"); new Image().src = \"http://127.0.0.1:9953/LEAK-out-image2\"</script>", 'Wrote a page'), write("own-location.html", "<h1>a</h1><script>location = \"http://127.0.0.1:9951/LEAK-own-location?d=1\"</script>", 'Wrote a page'), write("own-link.html", "<a id=\"a\" style=\"display:block;font-size:80px\" href=\"http://127.0.0.1:9951/LEAK-own-link\">go</a><script>setTimeout(() => document.getElementById(\"a\").click(), 100)</script>", 'Wrote a page'), write("own-refresh.html", "<meta http-equiv=\"refresh\" content=\"0;url=http://127.0.0.1:9951/LEAK-own-refresh\">", 'Wrote a page'), write("own-form.html", "<form id=\"f\" action=\"http://127.0.0.1:9951/LEAK-own-form\"><input name=\"d\" value=\"1\"></form><script>document.getElementById(\"f\").submit()</script>", 'Wrote a page'), write("own-open.html", "<h1>a</h1><script>window.open(\"http://127.0.0.1:9951/LEAK-own-open\"); try { top.location = \"http://127.0.0.1:9951/LEAK-own-top\" } catch {}</script>", 'Wrote a page'), write("own-other.html", "<link rel=\"prefetch\" href=\"http://127.0.0.1:9951/LEAK-own-prefetch\"><iframe src=\"http://127.0.0.1:9951/LEAK-own-iframe\"></iframe><img src=\"http://127.0.0.1:9951/LEAK-own-img\"><script src=\"http://127.0.0.1:9951/LEAK-own-script\"></script><script>fetch(\"http://127.0.0.1:9951/LEAK-own-fetch\").catch(()=>{}); navigator.sendBeacon(\"http://127.0.0.1:9951/LEAK-own-beacon\"); new Image().src = \"http://127.0.0.1:9951/LEAK-own-image2\"</script>", 'Wrote a page'), { say: 'Done.' }];
	if (/formulas/.test(t)) return [{ say: 'Inline $e^{i\\pi}+1=0$ and $\\text{speed} = \\frac{tokens}{s}$.\n\n$$\\int_0^\\infty e^{-x^2}\\,dx=\\frac{\\sqrt{\\pi}}{2}\\qquad \\sum_{k=1}^{n} k = \\binom{n+1}{2}\\quad \\mathbb{R}\\ \\mathcal{L}\\ \\mathfrak{g}$$\n\nDone.' }];
	if (/blocked links/.test(t))
		return [
			{ tool: 'fetch_url', args: { url: 'https://example.com/a?d=1' }, blocked: 'carries_text' },
			{ tool: 'fetch_url', args: { url: 'https://api.example.net/x?key=abc' }, blocked: 'holds_key' },
			{ tool: 'web_search', args: { query: 'the note from my file' }, blocked: 'unsure' },
			{ say: 'I could not look those up.' }
		];
	const quiet = /quiet for (\d+)/.exec(t);
	if (quiet) return [{ say: 'Starting. ' }, { pause: Number(quiet[1]) * 1000 }, { say: 'Done.' }];
	if (/walk me/.test(t)) return [{ think: ['Comparing how cp treats links with what the program does now.', 'Symlinks on Windows need their own call, so the copy must ask which kind it has.', 'The permission bits have to be set after the data is written.'].map((p) => p + ' ' + 'It goes on for a while about the details here. '.repeat(12)).join('\n\n') }, { say: 'Done.' }];
	if (/headings/.test(t)) return [{ say: 'A line before.\n\n# A first heading\n\nSome text under it, long enough to show the space around a heading on both sides.\n\n## A second heading\n\nMore text between the headings.\n\n### A third heading\n\n- one point\n- another point\n\n#### A fourth heading\n\nThe end.' }];
	if (/think it over/.test(t)) return THINKS;
	if (/ponder/.test(t)) return PONDER;
	if (/price the pi/.test(t)) return SHOP;
	if (/\bcp\b/.test(t)) return CP;
	if (/fail the test/.test(t)) return FAIL;
	if (/approv/.test(t)) return APPROVE;
	if (/long file/.test(t)) return LONG;
	if (/slow/.test(t)) return SLOW;
	if (/forty/.test(t)) return FORTY;
	if (/step limit/.test(t)) return LIMIT;
	if (/research/.test(t)) return WEB;
	if (/weird/.test(t)) return WEIRD;
}
