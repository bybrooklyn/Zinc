// One clock for every running time on the page; it ticks only while something reads it.
import { createSubscriber } from 'svelte/reactivity';

const tick = createSubscriber((update) => {
	const timer = setInterval(update, 500);
	return () => clearInterval(timer);
});

export function now(): number {
	tick();
	return Date.now();
}
