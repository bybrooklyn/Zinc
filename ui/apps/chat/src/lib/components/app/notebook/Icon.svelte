<script lang="ts">
	// The drawing's own icons.
	const PATHS = {
		new: 'M12 5v14M5 12h14',
		search: 'M11 4a7 7 0 1 0 0 14a7 7 0 0 0 0-14zM20 20l-4-4',
		files: 'M4 6h6l2 2h8v11H4z',
		settings: 'M4 7h10M18 7h2M4 17h2M10 17h10M16 5v4M8 15v4',
		stop: 'M7 7h10v10H7z',
		send: 'M12 19V5M6 11l6-6 6 6',
		copy: 'M9 9h10v10H9zM5 15V5h10',
		zinc: 'M3 4h18l-3 4H3zM16 10l-5 4H8l5-4zM6 16h15v4H3z'
	};
	let { name, size = 20 }: { name: keyof typeof PATHS; size?: number } = $props();
</script>

<svg aria-hidden="true" fill={name === 'zinc' ? 'currentColor' : 'none'} height={size} stroke={name === 'zinc' ? 'none' : 'currentColor'} stroke-linecap="round" stroke-linejoin="round" stroke-width="1.7" viewBox="0 0 24 24" width={size}><path d={PATHS[name]} /></svg>
