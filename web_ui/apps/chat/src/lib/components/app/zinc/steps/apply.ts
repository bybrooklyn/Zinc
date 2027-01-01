// The server's `event: zinc` tool records onto a reply's steps.
import type { ShowAsk, ToolStep } from '#lib/types/database.d.ts';

export type ToolEvent = { type: string; id?: string; name?: string; field?: string; delta?: string; reason?: string; output?: string } & Record<string, unknown>;

/** live output kept: enough to read, not enough to weigh the page down */
const OUTPUT_MAX = 256 * 1024;

export function applyTool(tools: ToolStep[], ev: ToolEvent, at: number, now: number, thoughtAt = 0): void {
	const { type, field, delta, output, ...fields } = ev;
	let step = fields.id ? tools.find((t) => t.id === fields.id) : undefined;
	if (!step && type === 'tool_progress') step = tools.findLast((t) => t.ok === undefined && !t.waiting);
	if (!step) {
		if (type === 'tool_progress' || !fields.id) return;
		tools.push({ id: fields.id, name: fields.name ?? '', at, startedAt: now, ...(thoughtAt && { thoughtAt }) });
		step = tools.at(-1)!;
	}
	if (type === 'tool_writing') {
		if (fields.name) step.name = fields.name;
		if (field) {
			// not `??=` in one go: on a reactive step that hands back the plain object
			step.input ??= {};
			step.input[field] = (step.input[field] ?? '') + (delta ?? '');
		}
		step.writing = true;
		return;
	}
	step.writing = false;
	if (type === 'tool_drop') {
		step.dropped = fields.reason || 'Not run';
		step.ok = false;
		step.waiting = false;
		return;
	}
	if (type === 'tool_progress') {
		if (typeof fields.summary === 'string' && fields.summary) step.summary = fields.summary;
		if (output) {
			const all = (step.output ?? '') + output;
			step.output = all.length > OUTPUT_MAX ? all.slice(all.indexOf('\n', all.length - OUTPUT_MAX) + 1) : all;
		}
		return;
	}
	Object.assign(step, fields, output !== undefined ? { output } : {});
	if (type === 'show_ask') {
		// ZInC: `show` choose — the options stand on the step, and it waits like an approval
		step.showAsk = { question: String(fields.question ?? ''), options: (fields.options as ShowAsk['options']) ?? [] };
	}
	step.waiting = type === 'tool_approval' || type === 'show_ask';
	if (type === 'tool_start') step.startedAt = now;
}
