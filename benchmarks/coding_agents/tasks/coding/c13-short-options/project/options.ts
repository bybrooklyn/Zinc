/** Reads command line options. Long names may be shortened as long as only one option begins that way. */

export type Kind = 'flag' | 'text' | 'number' | 'list';

export interface Option {
  name: string;
  kind: Kind;
  letter?: string;
  fallback?: unknown;
}

export interface Result {
  values: Record<string, unknown>;
  rest: string[];
}

export class UsageError extends Error {}

/** The option that a word like "--ver" means. */
function find(options: Option[], word: string): Option {
  const name = word.replace(/^--/, '');
  const hits = options.filter((o) => o.name.includes(name));
  if (hits.length === 0) throw new UsageError(`unknown option: ${word}`);
  if (hits.length > 1) {
    const all = hits.map((o) => `--${o.name}`).join(', ');
    throw new UsageError(`ambiguous option: ${word} could be ${all}`);
  }
  return hits[0];
}

function byLetter(options: Option[], letter: string): Option {
  const hit = options.find((o) => o.letter === letter);
  if (!hit) throw new UsageError(`unknown option: -${letter}`);
  return hit;
}

function convert(o: Option, text: string): unknown {
  if (o.kind !== 'number') return text;
  const n = Number(text);
  if (text.trim() === '' || Number.isNaN(n)) throw new UsageError(`--${o.name} needs a number, not "${text}"`);
  return n;
}

function store(values: Record<string, unknown>, o: Option, v: unknown): void {
  if (o.kind === 'list') (values[o.name] as unknown[]).push(v);
  else values[o.name] = v;
}

/**
 * Forms: --name value, --name=value, -n value, -nvalue, -abc for three flags, -- for "only files from here on".
 * Options and other words may be mixed.
 */
export function parse(options: Option[], argv: string[]): Result {
  const values: Record<string, unknown> = {};
  for (const o of options) values[o.name] = o.fallback ?? (o.kind === 'flag' ? false : o.kind === 'list' ? [] : null);
  const rest: string[] = [];

  let i = 0;
  const next = (o: Option): string => {
    if (i >= argv.length) throw new UsageError(`--${o.name} needs a value`);
    return argv[i++];
  };

  while (i < argv.length) {
    const word = argv[i++];
    if (word === '--') {
      rest.push(...argv.slice(i));
      break;
    }
    if (word.startsWith('--')) {
      const at = word.indexOf('=');
      const o = find(options, at < 0 ? word : word.slice(0, at));
      if (o.kind === 'flag') {
        if (at >= 0) throw new UsageError(`--${o.name} takes no value`);
        values[o.name] = true;
      } else {
        store(values, o, convert(o, at < 0 ? next(o) : word.slice(at + 1)));
      }
    } else if (word.startsWith('-') && word.length > 1) {
      for (let k = 1; k < word.length; k++) {
        const o = byLetter(options, word[k]);
        if (o.kind === 'flag') {
          values[o.name] = true;
          continue;
        }
        store(values, o, convert(o, k + 1 < word.length ? word.slice(k + 1) : next(o)));
        break;
      }
    } else {
      rest.push(word);
    }
  }
  return { values, rest };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
