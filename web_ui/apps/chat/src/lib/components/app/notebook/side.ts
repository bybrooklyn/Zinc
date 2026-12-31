// The chat list's width.
export const SIDE_USUAL = 250;
export const SIDE_MIN = 200;
export const SIDE_MAX = 420;
/** pulled narrower than this it folds to the rail */
export const SIDE_FOLD = 150;
export const SIDE_STEP = 40;
export const fitSide = (w: number) => Math.round(Math.min(Math.max(w, SIDE_MIN), SIDE_MAX));
