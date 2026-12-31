import { expect, test } from 'bun:test';
import { thinkingFields } from '../src/lib/utils/thinking.ts';

test('Auto sends no reasoning_effort: a phone without the key got 400 on its first message', () => {
	expect(thinkingFields('auto')).toEqual({});
	expect(thinkingFields(undefined)).toEqual({});
	expect(thinkingFields('off')).toEqual({ chat_template_kwargs: { enable_thinking: false } });
	for (const l of ['low', 'medium', 'high', 'xhigh']) expect(thinkingFields(l)).toEqual({ reasoning_effort: l });
});
