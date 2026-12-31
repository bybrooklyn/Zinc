// Files a shell command writes through a here-document, shown as written files.
export interface Written {
	path: string;
	content: string;
	append: boolean;
}

const TAG = /<<-?\s*(['"]?)([A-Za-z_]\w*)\1/;

export function heredocs(code: string): { files: Written[]; rest: string } {
	const lines = code.split('\n');
	const files: Written[] = [];
	const rest: string[] = [];
	for (let i = 0; i < lines.length; i++) {
		const line = lines[i];
		const tag = TAG.exec(line);
		const head = tag && /(^|.*(?:&&|;)\s*)(cat|tee)\b([^;&|]*)$/.exec(line);
		if (!tag || !head) {
			rest.push(line);
			continue;
		}
		const words = head[3].replace(TAG, ' ').replace(/\d?>\s*\/dev\/null/, ' ');
		const to = head[2] === 'cat' ? /(>>?)\s*(['"]?)([^\s'"<>]+)\2/.exec(words) : /^\s*(-a\s+)?(['"]?)([^\s'"<>-][^\s'"<>]*)\2/.exec(words);
		if (!to) {
			rest.push(line);
			continue;
		}
		const body: string[] = [];
		const dash = line.includes('<<-');
		for (i++; i < lines.length; i++) {
			const l = dash ? lines[i].replace(/^\t+/, '') : lines[i];
			if (l === tag[2]) break;
			body.push(l);
		}
		const before = head[1].replace(/\s*(&&|;)\s*$/, '');
		if (before.trim()) rest.push(before);
		files.push({ path: to[3], content: body.join('\n'), append: to[1] === '>>' || !!to[1]?.startsWith('-a') });
	}
	return { files, rest: rest.join('\n').trim() };
}
