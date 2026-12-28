<script lang="ts">
	// One step: its line (what, how long) and, when open, what it did.
	import { ChevronRight, LoaderCircle, ShieldQuestion, X } from '@lucide/svelte';
	import { ChatMessageActionCardPermissionRequest } from '#lib/components/app/index.ts';
	import { chatStore } from '#lib/stores/index.ts';
	import type { ToolStep } from '#lib/types/index.ts';
	import StepBody from './StepBody.svelte';
	import { now } from './clock.ts';
	import { arg, duration, kindOf, label, stateOf } from './labels.ts';
	import { heredocs } from './heredoc.ts';

	interface Props {
		step: ToolStep;
		open: boolean;
		onToggle: () => void;
		shown?: string;
	}
	let { onToggle, open, shown, step }: Props = $props();

	const state = $derived(stateOf(step));
	const busy = $derived(state === 'running' || state === 'writing');
	const ms = $derived(step.ms ?? (busy && step.startedAt ? now() - step.startedAt : undefined));
	const lines = $derived.by(() => {
		if (step.ok !== undefined) return undefined;
		const text = arg(step, 'content') || (kindOf(step.name) === 'run' ? heredocs(arg(step, 'code')).files.map((f) => f.content).join('\n') : '');
		return text ? text.split('\n').length : undefined;
	});
</script>

<div class={['zs-step', `zs-${state}`, open && 'zs-open', busy && (ms ?? 0) >= 60_000 ? 'zs-hot' : busy && (ms ?? 0) >= 10_000 ? 'zs-warm' : '']}>
	<button aria-expanded={open} class="zs-line" onclick={onToggle} type="button">
		{#if state === 'waiting'}<ShieldQuestion aria-hidden="true" class="zs-icon" />
		{:else if busy}<LoaderCircle aria-hidden="true" class="zs-icon zs-spin" />
		{:else if state === 'failed'}<X aria-hidden="true" class="zs-icon" />
		{:else}<ChevronRight aria-hidden="true" class="zs-icon zs-chevron" />{/if}
		<span class="zs-what">{label(step)}{#if busy && lines}, line {lines}{/if}{#if state === 'waiting'}: waiting for your permission{/if}{#if busy}<span class="sr-only">, running</span>{/if}</span>
		<span class="zs-meta">
			{ms !== undefined && ms >= 100 && state !== 'skipped' ? duration(ms) : ''}
		</span>
	</button>
	{#if open}
		<div class="zs-body"><StepBody {shown} {step} /></div>
	{/if}
	{#if step.waiting}
		<div class="zs-body">
			<ChatMessageActionCardPermissionRequest
				onDecision={(d) => chatStore.approve(step, d)}
				toolName={step.name}
				untrusted={step.reason === 'untrusted_content'}
			/>
		</div>
	{/if}
</div>
