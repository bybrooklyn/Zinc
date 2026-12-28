import { expect, mock, test } from 'bun:test';

mock.module('../src/lib/components/app/notebook/notices.svelte.ts', () => ({ notices: {} }));
const { watcher } = await import('../src/lib/components/app/notebook/link.ts');

test('says Zinc is not answering, then not running, and leaves when it is back', async () => {
	const said: string[] = [];
	const say = { say: (n: { text: string }) => said.push(n.text), clear: () => said.push('') } as never;
	let time = 0;
	let backs = 0;
	const lost = watcher({ alive: async () => time > 30_000, back: () => backs++ }, say, async (ms) => void (time += ms), () => time);
	const a = lost();
	expect(lost()).toBe(a); // one look at a time
	await a;
	expect(said).toEqual(['Zinc isn’t answering. Trying again…', 'Zinc isn’t running.', '']);
	expect(backs).toBe(1);
});
