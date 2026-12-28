// What Zinc is doing right now, so something always moves and says what it is.
export type Doing = 'reading' | 'thinking' | 'answering' | 'writing' | 'waiting' | 'running' | 'digesting';

export interface Activity {
	doing: Doing;
	since: number;
	/** what is being written or run */
	what?: string;
}

/** the same work keeps its clock */
export function next(prev: Activity | null, doing: Doing, now: number, what?: string): Activity {
	return prev?.doing === doing && prev.what === what ? prev : { doing, since: now, what };
}

export function words(a: Activity): string {
	switch (a.doing) {
		case 'reading':
			return 'Reading the conversation';
		case 'thinking':
			return 'Thinking';
		case 'answering':
			return 'Working';
		case 'writing':
			return a.what ? `Writing ${a.what}` : 'Preparing a step';
		case 'waiting':
			return 'Waiting for your permission';
		case 'running':
			return a.what ? `Running: ${a.what}` : 'Running';
		case 'digesting':
			return 'Reading the result';
	}
}
