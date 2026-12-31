// run_code's result text (for the model) read back into what a person wants to see.
export interface Run {
	stdout: string;
	stderr: string;
	exit?: number;
	notes: string[];
}

export function parseRun(text: string): Run {
	if (!text.startsWith('stdout:\n')) return { stdout: text, stderr: '', notes: [] };
	let body = text.slice('stdout:\n'.length);
	const notes: string[] = [];
	let exit: number | undefined;
	const end = body.lastIndexOf('\nexit code ');
	if (end >= 0) {
		const tail = body.slice(end + 1).split('\n');
		body = body.slice(0, end);
		const m = /^exit code (-?\d+)(.*)$/.exec(tail[0]);
		exit = m ? Number(m[1]) : undefined;
		if (m?.[2].includes('time limit')) notes.push('Stopped at the time limit.');
		if (m?.[2].includes('out of memory')) notes.push('It likely ran out of memory.');
		if (tail.includes('[output cut]')) notes.push('The output was cut.');
		if (tail.some((l) => l.startsWith('[the workspace is at its'))) notes.push('The workspace is full.');
	}
	// the list of files is written for the model
	body = body.replace(/\nnew or changed workspace files \(shown to the user\):.*$/s, '');
	const cut = /\n\[\.\.\. cut: \d+ of \d+ bytes shown\]$/.exec(body);
	if (cut) {
		body = body.slice(0, cut.index);
		notes.push('The output was cut.');
	}
	const err = body.lastIndexOf('\nstderr:\n');
	const stdout = err >= 0 ? body.slice(0, err) : body;
	const stderr = err >= 0 ? body.slice(err + '\nstderr:\n'.length) : '';
	return { stdout: stdout.replace(/\n+$/, ''), stderr: stderr.replace(/\n+$/, ''), exit, notes };
}
