import { local } from '../src/lib/components/app/zinc/panel/page.ts';
import { treeRows } from '../src/lib/components/app/zinc/panel/tree.ts';
import { crc32, zip } from '../src/lib/components/app/zinc/panel/zip.ts';
import { expect, test } from 'bun:test';
import { findLines } from '../src/lib/components/app/zinc/panel/find.ts';
import { filesOf, isBuildOutput, mainFile } from '../src/lib/components/app/zinc/steps/files.ts';
import type { ToolStep } from '../src/lib/types/database.d.ts';

test('build output, caches, lock and hidden files are told apart', () => {
	for (const p of ['rcp/target/release/.cargo-build-lock', 'target/debug/rcp', 'a/node_modules/x.js', '.env', 'Cargo.lock', 'package-lock.json', '__pycache__/a.pyc', 'dist/app.js'])
		expect(isBuildOutput(p)).toBe(true);
	for (const p of ['rcp/src/main.rs', 'rcp/Cargo.toml', 'targets.md', 'build.rs', 'notes/lock.txt']) expect(isBuildOutput(p)).toBe(false);
});

test('a file a tool wrote keeps that, and the one written last is the latest', () => {
	const t = (o: Partial<ToolStep> & { id: string; name: string }): ToolStep => ({ ok: true, ...o });
	const files = filesOf([
		t({ id: '1', name: 'write_file', args: { path: 'a.rs', content: 'x' } }),
		t({ id: '2', name: 'write_file', args: { path: 'b.rs', content: 'x\ny' } }),
		t({ id: '3', name: 'run_code', args: { code: 'cargo build' }, files: [{ name: 'target/x', url: '/zinc/files/x' }, { name: 'a.rs', url: '/zinc/files/a' }] }),
		t({ id: '4', name: 'edit_file', args: { path: 'a.rs' } })
	] as ToolStep[]);
	expect(files.map((f) => [f.path, !!f.tool])).toEqual([['a.rs', true], ['b.rs', true], ['target/x', false]]);
	expect([...files].sort((a, b) => b.at - a.at)[0].path).toBe('a.rs');
	expect(mainFile(files)).toBe('b.rs');
});

test('the lines that hold the words', () => {
	expect(findLines('fn main() {\n  Main();\n}', 'main')).toEqual([0, 1]);
	expect(findLines('abc', '')).toEqual([]);
});

test('a zip every unzipper reads', async () => {
	const out = zip([{ name: 'a/b.txt', data: new TextEncoder().encode('hello') }, { name: '../../up.txt', data: new Uint8Array() }]);
	expect(crc32(new TextEncoder().encode('hello'))).toBe(0x3610a686);
	const path = `${process.env.TMPDIR ?? '/tmp'}/zinc-zip-test-${process.pid}.zip`;
	await Bun.write(path, out);
	const py = Bun.spawnSync(['python3', '-I', '-c', 'import sys,zipfile;z=zipfile.ZipFile(sys.argv[1]);assert z.testzip() is None;print(z.namelist(),z.read("a/b.txt"))', path]);
	await Bun.file(path).delete();
	expect(py.stdout.toString().trim()).toBe("['a/b.txt', 'up.txt'] b'hello'");
});

test('the tree: folders first, each once', () => {
	expect(treeRows(['b.txt', 'src/main.rs', 'src/a/x.rs', 'Cargo.toml']).map((r) => `${r.depth}:${r.name}${r.path ? '' : '/'}`)).toEqual(['0:src/', '1:a/', '2:x.rs', '1:main.rs', '0:b.txt', '0:Cargo.toml']);
});

test("only the chat's own files are put into a page", () => {
	expect(local('site/index.html', 'css/a.css?v=2')).toBe('site/css/a.css');
	expect(local('site/index.html', '../x.js')).toBe('x.js');
	expect(local('index.html', '/img/a%20b.png')).toBe('img/a b.png');
	for (const ref of ['https://example.com/a.js', '//example.com/a', 'data:,x', '#top', '../../etc', 'javascript:alert(1)']) expect(local('site/index.html', ref)).toBeUndefined();
});
