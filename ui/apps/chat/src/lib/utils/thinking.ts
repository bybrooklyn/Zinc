/** A thinking level as /v1/chat/completions takes it. 'auto' is no value of reasoning_effort (zn
 *  answers 400): it is asked for by the X-Zinc-Think header, which stream() sends. */
export function thinkingFields(level: unknown): Record<string, unknown> {
	if (level === 'off') return { chat_template_kwargs: { enable_thinking: false } };
	return level === 'auto' || !level ? {} : { reasoning_effort: level };
}
