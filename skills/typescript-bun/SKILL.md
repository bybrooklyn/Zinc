---
name: typescript-bun
description: TypeScript 6 and 7, tsconfig.json and Bun (bun:test, Bun.serve, bun:sqlite). Use before writing or fixing .ts files in a project with tsconfig.json or bun.lock.
---
# TypeScript 7 and Bun

`bun.lock` means Bun: use `bun install`, `bun add`, `bun run`, `bun test`, never npm or npx beside it. Look at package.json, `bunx tsc -v` and tsconfig.json first.

**Bun runs TypeScript without checking types.** After a change run `bunx tsc --noEmit` (or the project's check script).

## 1. tsconfig.json: TypeScript 6 and 7 changed the defaults

```json
{
  "compilerOptions": {
    "target": "ESNext",
    "module": "Preserve",
    "moduleResolution": "bundler",
    "types": ["bun"],
    "strict": true,
    "noEmit": true,
    "allowImportingTsExtensions": true,
    "verbatimModuleSyntax": true
  }
}
```

- `types` is now `[]`: global types come only if listed (`"bun"`, `"node"`). `Cannot find name 'process'` or `'Bun'` means this. `bun add -d @types/bun`.
- `strict` is now on. `rootDir` is now the tsconfig's folder.
- Removed in 7: `baseUrl` (make `paths` relative to the tsconfig), `moduleResolution: "node"`, `target: "es5"`, `outFile`.
- `tsc file.ts` beside a tsconfig.json is an error: run `tsc` alone.
- TypeScript 7 has no programmatic API yet: tools like typescript-eslint need TypeScript 6 installed as `typescript`.

## 2. Code that type checks

```ts
type Shape = { kind: "circle"; r: number } | { kind: "rect"; w: number; h: number };

function area(s: Shape): number {
  switch (s.kind) {
    case "circle": return Math.PI * s.r ** 2;
    case "rect": return s.w * s.h;
    default: { const never: never = s; return never; } // a new kind fails to compile
  }
}

const sizes = { small: 1, big: 2 } satisfies Record<string, number>; // checked, keys kept
const xs = [1, 2];
const head: number | undefined = xs[0]; // with noUncheckedIndexedAccess it can be undefined

function parse(text: string): { id: number } {
  const v: unknown = JSON.parse(text); // unknown, then check. WRONG: as { id: number }
  if (typeof v === "object" && v !== null && "id" in v && typeof v.id === "number") return { id: v.id };
  throw new Error("no id");
}

console.log(area({ kind: "rect", w: sizes.big, h: head ?? 0 }), parse('{"id":1}').id);
```

- With `verbatimModuleSyntax`, import types with `import type { X }`.
- Avoid `any`, `as` and `!`: they hide the error instead of fixing it.
- Every promise is awaited or handled. `for (const x of xs) await f(x)`, or `Promise.all`; `forEach(async ...)` waits for nothing.

## 3. Bun's own parts (use them before adding a package)

```ts test
import { test, expect, mock } from "bun:test";
import { Database } from "bun:sqlite";
import { $ } from "bun";

test("files, shell, sqlite", async () => {
  const path = import.meta.dir + "/x.json";
  await Bun.write(path, JSON.stringify({ a: 1 }));
  expect(await Bun.file(path).json()).toEqual({ a: 1 });
  expect(await Bun.file(path + ".no").exists()).toBe(false);

  const name = "a b"; // interpolation is quoted: no injection
  expect((await $`echo ${name}`.text()).trim()).toBe("a b");

  const db = new Database(":memory:"); // not better-sqlite3
  db.run("create table t (n integer)");
  db.query("insert into t values (?)").run(2);
  expect(db.query("select n from t").all()).toEqual([{ n: 2 }]);
});

test("server", async () => {
  // routes instead of express for a small server
  using server = Bun.serve({
    port: 0,
    routes: { "/u/:id": req => Response.json({ id: req.params.id }) },
    fetch: () => new Response("no", { status: 404 }),
  });
  const res = await fetch(new URL("/u/7", server.url));
  expect(await res.json()).toEqual({ id: "7" });
  const f = mock((n: number) => n + 1);
  expect(f(1)).toBe(2);
  expect(f).toHaveBeenCalledTimes(1);
});
```

## 4. Test and read errors

- `bun test name_part`, `bun test -t "test name"`. Tests are `*.test.ts`.
- `bunx tsc --noEmit`: fix the first error in your own file; a long type error says the cause in its last line.
- `Cannot find module`: check the spelling and package.json, then `bun install`. Do not write versions from memory: `bun add name`.
