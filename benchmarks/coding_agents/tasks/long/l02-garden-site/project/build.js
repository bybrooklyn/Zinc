import { mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';

const escape = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');

/** Headings (#, ##, ###) and paragraphs: lines up to an empty line belong together. */
function html(text) {
  const out = [];
  let lines = [];
  const end = () => {
    if (lines.length) out.push(`<p>${escape(lines.join(' '))}</p>`);
    lines = [];
  };
  for (const line of text.split('\n')) {
    const h = /^(#{1,3}) +(.*)$/.exec(line);
    if (h || !line.trim()) end();
    if (h) out.push(`<h${h[1].length}>${escape(h[2])}</h${h[1].length}>`);
    else if (line.trim()) lines.push(line.trim());
  }
  end();
  return out.join('\n');
}

mkdirSync('public', { recursive: true });
for (const file of readdirSync('pages').filter((f) => f.endsWith('.md'))) {
  const name = file.slice(0, -3);
  const body = html(readFileSync(`pages/${file}`, 'utf8'));
  writeFileSync(`public/${name}.html`, `<!doctype html>\n<html lang="en">\n<head><meta charset="utf-8"><title>${escape(name)}</title></head>\n<body>\n${body}\n</body>\n</html>\n`);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
