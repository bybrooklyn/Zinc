<script lang="ts">
	import Chat from '#lib/components/app/notebook/Chat.svelte';
	import { ZincSetupWizard } from '#lib/components/app/index.ts';

	let { children } = $props();
</script>

<Chat />

<!-- ZInC: first-run setup over the chat -->
<ZincSetupWizard />

{@render children?.()}
