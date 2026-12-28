<script lang="ts">
	// ZInC: the figures of a reply (or of reading its prompt) in one quiet line.
	import { STATS_UNITS } from '#lib/constants/index.ts';
	import { ChatMessageStatisticsMode } from '#lib/enums/index.ts';
	import { formatPerformanceTime } from '#lib/utils/index.ts';

	interface Props {
		predictedTokens?: number;
		predictedMs?: number;
		promptTokens?: number;
		promptMs?: number;
		mode?: ChatMessageStatisticsMode;
	}

	let { mode = ChatMessageStatisticsMode.GENERATION, predictedMs, predictedTokens, promptMs, promptTokens }: Props = $props();

	const reading = $derived(mode === ChatMessageStatisticsMode.READING);
	const tokens = $derived(reading ? promptTokens : predictedTokens);
	const ms = $derived(reading ? promptMs : predictedMs);
</script>

{#if tokens && ms}
	<span class="text-caption text-muted-foreground tabular-nums">
		{reading ? 'Read ' : ''}{tokens.toLocaleString()} tokens · {formatPerformanceTime(ms)} · {((tokens / ms) * 1000).toFixed(1)}
		{STATS_UNITS.TOKENS_PER_SECOND}
	</span>
{/if}
