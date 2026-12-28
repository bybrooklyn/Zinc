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
