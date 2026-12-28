import { notices } from '#lib/components/app/notebook/notices.svelte.ts';
import { copied } from './clipboard-mark.ts';

export async function copyToClipboard(
	text: string,
	_successMessage = 'Copied',
	errorMessage = 'Couldn’t copy.'
): Promise<boolean> {
	try {
		// Try modern clipboard API first (secure contexts only)
		if (navigator.clipboard && navigator.clipboard.writeText) {
			await navigator.clipboard.writeText(text);
			copied();
			return true;
		}
		// Fallback for non-secure contexts
		const textArea = document.createElement('textarea');
		textArea.value = text;
		textArea.style.position = 'fixed';
		textArea.style.left = '-999999px';
		textArea.style.top = '-999999px';
		document.body.appendChild(textArea);
		textArea.focus();
		textArea.select();
		const successful = document.execCommand('copy');
		document.body.removeChild(textArea);
		if (successful) {
			copied();
			return true;
		} else {
			throw new Error('execCommand failed');
		}
	} catch (error) {
		console.error('Failed to copy to clipboard:', error);
		notices.say({ text: errorMessage });
		return false;
	}
}

export async function copyCodeToClipboard(
	rawCode: string,
	_successMessage = 'Code copied',
	errorMessage = 'Couldn’t copy.'
): Promise<boolean> {
	return copyToClipboard(rawCode, _successMessage, errorMessage);
}
