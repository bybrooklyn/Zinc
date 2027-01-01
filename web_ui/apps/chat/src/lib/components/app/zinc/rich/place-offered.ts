/**
 * The message box after a rich answer's button: its line replaces the one a button put there
 * before (`last`), so clicks never pile up. A line the person changed is theirs and stays.
 */
export function placeOffered(message: string, last: string, next: string): string {
	for (let at = last ? message.indexOf(last) : -1; at >= 0; at = message.indexOf(last, at + 1)) {
		const end = at + last.length;
		if ((at === 0 || message[at - 1] === '\n') && (end === message.length || message[end] === '\n'))
			return message.slice(0, at) + next + message.slice(end);
	}
	return message.trim() ? `${message.trimEnd()}\n${next}` : next;
}
