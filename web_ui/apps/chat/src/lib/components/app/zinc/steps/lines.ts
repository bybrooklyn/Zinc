// A growing text as lines, without splitting all of it again on every delta.
export class Lines {
	lines: string[] = [''];
	longest = 0;
	private text = '';

	sync(text: string): number {
		if (!text.startsWith(this.text)) {
			this.lines = [''];
			this.longest = 0;
			this.text = '';
		}
		const add = text.slice(this.text.length);
		if (add) {
			const parts = add.split('\n');
			const last = this.lines.length - 1;
			this.lines[last] += parts[0];
			this.longest = Math.max(this.longest, this.lines[last].length);
			for (let i = 1; i < parts.length; i++) {
				this.lines.push(parts[i]);
				this.longest = Math.max(this.longest, parts[i].length);
			}
			this.text = text;
		}
		// a final newline ends the last line, it does not start another
		return text.endsWith('\n') ? this.lines.length - 1 : text ? this.lines.length : 0;
	}
}
