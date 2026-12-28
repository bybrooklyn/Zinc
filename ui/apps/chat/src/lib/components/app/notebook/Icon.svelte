<script lang="ts">
	// The drawing's own icons.
	const PATHS = {
		new: 'M12 5v14M5 12h14',
		search: 'M11 4a7 7 0 1 0 0 14a7 7 0 0 0 0-14zM20 20l-4-4',
		files: 'M4 6h6l2 2h8v11H4z',
		options: 'M4 7h10M18 7h2M4 17h2M10 17h10M16 5v4M8 15v4',
		settings:
			'M12 9.2a2.8 2.8 0 1 0 0 5.6a2.8 2.8 0 0 0 0-5.6zM10.24 5.64L10.48 3.13L13.52 3.13L13.76 5.64L15.25 6.26L17.2 4.65L19.35 6.8L17.74 8.75L18.36 10.24L20.87 10.48L20.87 13.52L18.36 13.76L17.74 15.25L19.35 17.2L17.2 19.35L15.25 17.74L13.76 18.36L13.52 20.87L10.48 20.87L10.24 18.36L8.75 17.74L6.8 19.35L4.65 17.2L6.26 15.25L5.64 13.76L3.13 13.52L3.13 10.48L5.64 10.24L6.26 8.75L4.65 6.8L6.8 4.65L8.75 6.26z',
		stop: 'M7 7h10v10H7z',
		send: 'M12 19V5M6 11l6-6 6 6',
		copy: 'M9 9h10v10H9zM5 15V5h10',
		panel: 'M4 5h16v14H4zM9 5v14',
		check: 'M5 12.5l4.5 4.5L19 7',
		term: 'M7 5h10a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V8a3 3 0 0 1 3-3zM8 10l2.5 2L8 14M12.5 15H16',
		pen: 'M5 19l1-4L16 5l3 3L9 18zM14 7l3 3',
		doc: 'M6 4h8l4 4v12H6zM14 4v4h4',
		globe: 'M12 3a9 9 0 1 0 0 18a9 9 0 0 0 0-18zM3 12h18M12 3c3 3 3 15 0 18M12 3c-3 3-3 15 0 18',
		plug: 'M9 4v4M15 4v4M7 8h10v3a5 5 0 0 1-10 0zM12 16v4',
		spark: 'M9 18h6M10 21h4M8.5 15a6 6 0 1 1 7 0c-.6.5-1 1.2-1 2h-5c0-.8-.4-1.5-1-2z',
		zinc: 'M3 4h18l-3 4H3zM16 10l-5 4H8l5-4zM6 16h15v4H3z'
	};
	let { name, size = 20 }: { name: keyof typeof PATHS; size?: number } = $props();
</script>

<svg aria-hidden="true" fill={name === 'zinc' ? 'currentColor' : 'none'} height={size} stroke={name === 'zinc' ? 'none' : 'currentColor'} stroke-linecap="round" stroke-linejoin="round" stroke-width="1.7" viewBox="0 0 24 24" width={size}><path d={PATHS[name]} /></svg>
