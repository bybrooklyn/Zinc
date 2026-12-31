import { type Option, parse, UsageError } from './options.ts';

export const options: Option[] = [
  { name: 'version', kind: 'flag', letter: 'V' },
  { name: 'no-verify', kind: 'flag' },
  { name: 'converse', kind: 'flag' },
  { name: 'output', kind: 'text', letter: 'o', fallback: 'dist' },
  { name: 'no-output-check', kind: 'flag' },
  { name: 'tag', kind: 'list', letter: 't' },
  { name: 'tag-prefix', kind: 'text', fallback: 'v' },
  { name: 'jobs', kind: 'number', letter: 'j', fallback: 1 },
];

export function main(argv: string[]): number {
  try {
    const { values, rest } = parse(options, argv);
    console.log(JSON.stringify({ ...values, files: rest }));
    return 0;
  } catch (e) {
    if (!(e instanceof UsageError)) throw e;
    console.error(`ship: ${e.message}`);
    return 2;
  }
}

if (import.meta.main) process.exitCode = main(process.argv.slice(2));
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
