// Puts the cursor in the message field. Called inside the click or key press itself, so no key
// typed during the change is lost and a phone may open its keyboard.
import { conversationsStore } from '#lib/stores/index.ts';

export const focusField = () => document.querySelector<HTMLTextAreaElement>('.nb-composer textarea')?.focus({ preventScroll: true });

export function startChat(): void {
	focusField();
	void conversationsStore.openNewChat();
}
