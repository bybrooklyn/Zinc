import { expect, test } from 'bun:test';
import { fitSide, SIDE_FOLD, SIDE_MIN, SIDE_USUAL } from '../src/lib/components/app/notebook/side.ts';

test('the list is 200 to 420 px wide, and folds below its narrowest', () => {
	expect([fitSide(10), fitSide(SIDE_USUAL), fitSide(999)]).toEqual([200, 250, 420]);
	expect(SIDE_FOLD).toBeLessThan(SIDE_MIN);
});
