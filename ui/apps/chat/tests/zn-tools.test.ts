import { expect, test } from 'bun:test';
import { TOOLS_ON, toolsSave } from '../src/lib/stores/settings/zn-tools.ts';

test('a save leaves the saved tools switch alone', () => {
	expect(toolsSave('manual')).toEqual({ mode: 'manual' });
	expect(toolsSave(undefined)).toEqual({ mode: 'auto' });
});

test('the button turns tools on', () => {
	expect(TOOLS_ON).toEqual({ tools: { enabled: true } });
});
