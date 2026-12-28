import { beforeEach, expect, mock, test } from 'bun:test';

mock.module('$app/env', () => ({ browser: true }));
const store = () => {
	const m = new Map<string, string>();
	return { clear: () => m.clear(), getItem: (k: string) => m.get(k) ?? null, setItem: (k: string, v: string) => void m.set(k, v), removeItem: (k: string) => void m.delete(k), all: () => [...m.values()].join() };
};
const disk = store();
const tab = store();
Object.assign(globalThis, { localStorage: disk, sessionStorage: tab });
const { SettingsService } = await import('../src/lib/services/settings.service.ts');
const load = () => SettingsService.loadConfig().config;
const save = (c: Record<string, unknown>) => SettingsService.saveConfig(c, []);

beforeEach(() => (disk.clear(), tab.clear()));

test('a new key, not remembered: this tab only', () => {
	save({ apiKey: 'sk-new' });
	expect(disk.all()).not.toContain('sk-new');
	expect(load().apiKey).toBe('sk-new');
	tab.clear(); // another tab
	expect(load().apiKey).toBeUndefined();
});

test('a new key, remembered: kept as before', () => {
	save({ apiKey: 'sk-new', apiKeyRemember: true });
	expect(disk.all()).toContain('sk-new');
	expect(tab.all()).not.toContain('sk-new');
	expect(load().apiKey).toBe('sk-new');
});

test('a key saved by an earlier page stays, shown as remembered', () => {
	disk.setItem('LlamaUi.config', '{"apiKey":"sk-old"}');
	expect(load()).toMatchObject({ apiKey: 'sk-old', apiKeyRemember: true });
	save(load());
	expect(disk.all()).toContain('sk-old');
});

test('switched off, it leaves the disk at once', () => {
	disk.setItem('LlamaUi.config', '{"apiKey":"sk-old"}');
	save({ ...load(), apiKeyRemember: false });
	expect(disk.all()).not.toContain('sk-old');
	expect(load().apiKey).toBe('sk-old');
});
