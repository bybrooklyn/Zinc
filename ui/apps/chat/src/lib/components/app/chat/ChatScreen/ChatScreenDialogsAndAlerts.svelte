<script lang="ts">
	// ZInC: an error stands beside its message (steps/Notice), so only the delete question is left
	import { DialogConversationDelete } from '#lib/components/app/index.ts';

	let { handleDeleteConfirm, showDeleteDialog = $bindable() } = $props();
</script>

<DialogConversationDelete
	bind:open={showDeleteDialog}
	onCancel={() => (showDeleteDialog = false)}
	onConfirm={handleDeleteConfirm}
/>
