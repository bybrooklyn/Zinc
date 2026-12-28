import { load, save, type Held, type Queues } from './held.ts';

class HeldStore {
	all = $state<Queues>(typeof localStorage === 'undefined' ? {} : load(localStorage));

	of(chat: string): Held[] {
		return this.all[chat] ?? [];
	}
	set(chat: string, q: Held[]): void {
		this.all[chat] = q;
		if (typeof localStorage !== 'undefined') save(localStorage, $state.snapshot(this.all));
	}
	add(chat: string, text: string): void {
		this.set(chat, [...this.of(chat), { id: `${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`, text }]);
	}
	drop(chat: string, id: string): void {
		this.set(chat, this.of(chat).filter((h) => h.id !== id));
	}
}

export const held = new HeldStore();
