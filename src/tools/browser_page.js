// The helper that looks at a page for Zinc's browser tool. It runs in a world of its own beside the
// page's: same document, its own variables. `z` holds the handles; each new document starts a new one.
(() => {
  if (globalThis.z) return;
  const els = new Map(), ids = new WeakMap();
  const SKIP = new Set(['SCRIPT', 'STYLE', 'TEMPLATE', 'NOSCRIPT', 'HEAD', 'META', 'LINK', 'TITLE']);
  const ROLES = new Set(['button', 'link', 'tab', 'checkbox', 'radio', 'menuitem', 'switch', 'option', 'combobox', 'textbox', 'slider']);
  const style = e => e.ownerDocument.defaultView.getComputedStyle(e);
  const words = s => (s || '').replace(/\s+/g, ' ').trim();
  const usable = e => {
    const t = e.tagName;
    if (t === 'A') return e.hasAttribute('href') || e.hasAttribute('onclick');
    if (t === 'BUTTON' || t === 'SELECT' || t === 'TEXTAREA' || t === 'SUMMARY') return true;
    if (t === 'INPUT') return e.type !== 'hidden';
    if (ROLES.has(e.getAttribute('role')) || e.hasAttribute('onclick') || e.isContentEditable && !e.parentElement?.isContentEditable) return true;
    if (e.hasAttribute('tabindex') && e.tabIndex >= 0) return true;
    return style(e).cursor === 'pointer' && !(e.parentElement && style(e.parentElement).cursor === 'pointer') && !e.closest('label,a[href],button');
  };
  const role = e => {
    const t = e.tagName, r = e.getAttribute('role');
    if (r) return r;
    if (t === 'A') return 'link';
    if (t === 'INPUT') return ['button', 'submit', 'reset', 'image'].includes(e.type) ? 'button' : e.type;
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA' || e.isContentEditable) return 'textbox';
    return t === 'BUTTON' || t === 'SUMMARY' ? 'button' : usable(e) ? 'clickable' : t.toLowerCase();
  };
  const name = e => {
    const t = e.tagName;
    const l = e.getAttribute('aria-label') || [...(e.labels || [])].map(x => x.innerText).join(' ');
    if (words(l)) return words(l);
    if (t === 'INPUT' && ['button', 'submit', 'reset'].includes(e.type)) return words(e.value) || e.type;
    if (t !== 'INPUT' && t !== 'SELECT' && t !== 'TEXTAREA') {
      const s = words(e.innerText || e.textContent);
      if (s) return s;
    }
    return words(e.getAttribute('placeholder') || e.getAttribute('title') || e.getAttribute('alt') || e.querySelector('img[alt]')?.alt || e.getAttribute('name') || e.id);
  };
  const state = e => {
    const s = [], t = e.tagName;
    if (e.matches(':disabled') || e.getAttribute('aria-disabled') === 'true') s.push('disabled');
    if (t === 'INPUT' && (e.type === 'checkbox' || e.type === 'radio')) { if (e.checked) s.push('checked'); }
    else if (t === 'SELECT') s.push('chosen: ' + words(e.selectedOptions[0]?.text) + '; of: ' + [...e.options].slice(0, 12).map(o => words(o.text)).join(', '));
    else if ((t === 'INPUT' && !['button', 'submit', 'reset', 'image'].includes(e.type) || t === 'TEXTAREA') && e.value !== '')
      s.push(e.type === 'password' ? 'filled' : 'value: ' + words(e.value).slice(0, 80));
    if (e.getAttribute('aria-expanded')) s.push(e.getAttribute('aria-expanded') === 'true' ? 'open' : 'closed');
    if (e.getAttribute('aria-selected') === 'true') s.push('selected');
    return s.join(', ');
  };
  const shown = e => {
    const s = style(e);
    return s.display !== 'none' && s.visibility !== 'hidden' && s.visibility !== 'collapse';
  };
  const sized = e => [...e.getClientRects()].some(r => r.width > 0 && r.height > 0);
  const number = e => {
    let n = ids.get(e);
    if (!n) ids.set(e, n = z.next++);
    els.set(n, e);
    return n;
  };
  const kids = e => e.shadowRoot ? e.shadowRoot.childNodes : e.tagName === 'SLOT' && e.assignedNodes().length ? e.assignedNodes() : e.childNodes;
  const walk = () => {
    const out = [];
    let line = '', canvas = false;
    const flush = () => { const s = words(line); if (s) out.push(s.length > 300 ? s.slice(0, 300) + '…' : s); line = ''; };
    const go = node => {
      if (out.length > 3000) return;
      if (node.nodeType === 3) { if (node.parentElement && style(node.parentElement).visibility !== 'hidden') line += node.data; return; }
      if (node.nodeType !== 1 || SKIP.has(node.tagName) || node.id === 'zinc-marks') return;
      const t = node.tagName, s = style(node);
      if (s.display === 'none') return;
      const block = !s.display.startsWith('inline') && s.display !== 'contents';
      if (block) flush();
      if (s.visibility !== 'hidden' && usable(node) && sized(node)) {
        flush();
        const many = [...node.querySelectorAll('a[href],button,input,select,textarea')].length > 0;
        out.push([number(node), role(node), many ? (node.getAttribute('aria-label') || node.id) : name(node), state(node)]);
        if (!many) return;
      } else if (t === 'IMG') {
        flush();
        if (node.complete && !node.naturalWidth) out.push(`image did not load: ${node.getAttribute('src')}`);
        else if (words(node.alt)) out.push(`image "${words(node.alt)}"`);
        return;
      } else if (t === 'CANVAS' || t === 'VIDEO') {
        flush(); canvas = true;
        const r = node.getBoundingClientRect();
        out.push(`${t.toLowerCase()} ${Math.round(r.width)}x${Math.round(r.height)} (only a picture shows it)`);
        return;
      } else if (t === 'IFRAME' || t === 'FRAME') {
        flush();
        let d = null;
        try { d = node.contentDocument; } catch (_) {}
        if (d?.body) { out.push(`frame ${node.getAttribute('src') || ''}:`); go(d.body); flush(); }
        else out.push(`frame ${node.getAttribute('src') || ''} (another origin: not shown)`);
        return;
      }
      if (/^H[1-6]$/.test(t)) line += '#'.repeat(+t[1]) + ' ';
      if (t === 'LI') line += '- ';
      if (t === 'TD' || t === 'TH') line += ' | ';
      if (t === 'BR') flush();
      for (const c of kids(node)) go(c);
      if (block && t !== 'TD' && t !== 'TH') flush();
    };
    if (document.documentElement) go(document.body || document.documentElement);
    flush();
    return { lines: out, canvas };
  };
  const deep = () => {
    const all = [];
    const go = root => root.querySelectorAll('*').forEach(e => {
      all.push(e);
      if (e.shadowRoot) go(e.shadowRoot);
      if (e.tagName === 'IFRAME') try { if (e.contentDocument) go(e.contentDocument); } catch (_) {}
    });
    go(document);
    return all.filter(e => !SKIP.has(e.tagName) && shown(e) && sized(e));
  };
  const say = e => `[${number(e)}] ${role(e)} "${name(e).slice(0, 60)}"`;
  // by handle number, else by the words on it
  const find = (key, any) => {
    if (typeof key === 'number') {
      const e = els.get(key);
      return e?.isConnected ? { e } : { err: `[${key}] is gone: the page changed since that look. Look again.` };
    }
    const want = words(key).toLowerCase(), all = deep();
    const use = all.filter(usable);
    let hit = use.filter(e => name(e).toLowerCase() === want);
    // a list to choose from is also known by what it shows
    if (!hit.length) hit = use.filter(e => e.tagName === 'SELECT' && words(e.selectedOptions[0]?.text).toLowerCase() === want);
    if (!hit.length) hit = use.filter(e => name(e).toLowerCase().includes(want));
    if (!hit.length) {
      const has = all.filter(e => e.tagName !== 'HTML' && e.tagName !== 'BODY' && words(e.innerText).toLowerCase().includes(want));
      hit = has.filter(e => !has.some(o => o !== e && e.contains(o)));
    }
    if (!hit.length) return { err: `nothing on the page says "${key}"` };
    if (hit.length > 1 && !any) return { err: `${hit.length} things say "${key}": ${hit.slice(0, 6).map(say).join(', ')}. Give the number.` };
    return { e: hit[0] };
  };
  const up = e => e.parentElement || e.getRootNode().host || null;
  const inside = (hit, e) => {
    for (let x = hit; x; x = up(x)) if (x === e || x.tagName === 'LABEL' && x.control === e) return true;
    return false;
  };
  // where an element is in the top window (it may stand in frames)
  const rect = e => {
    const r = e.getBoundingClientRect();
    let x = r.x, y = r.y;
    for (let w = e.ownerDocument.defaultView; w !== window && w.frameElement; w = w.parent) {
      const f = w.frameElement.getBoundingClientRect();
      x += f.x + w.frameElement.clientLeft; y += f.y + w.frameElement.clientTop;
    }
    return { x, y, w: r.width, h: r.height };
  };
  const z = globalThis.z = {
    next: 1,
    look: base => {
      z.next = Math.max(z.next, base);
      const r = walk();
      return { ...r, next: z.next, title: document.title, url: location.href, y: Math.round(scrollY), height: Math.round(document.documentElement?.scrollHeight || 0), width: Math.round(document.documentElement?.scrollWidth || 0) };
    },
    has: text => words(document.body?.innerText).toLowerCase().includes(words(text).toLowerCase()),
    // a place to click, or why it cannot be clicked
    aim: key => {
      const f = find(key);
      if (f.err) return f;
      const e = f.e, what = say(e);
      if (!shown(e) || !sized(e) || +style(e).opacity === 0) return { err: `${what} is hidden` };
      if (e.matches(':disabled') || e.getAttribute('aria-disabled') === 'true') return { err: `${what} is disabled` };
      e.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      const r = e.getClientRects()[0], o = rect(e), b = e.getBoundingClientRect();
      const x = r.x + r.width / 2, y = r.y + r.height / 2;
      const X = o.x + (x - b.x), Y = o.y + (y - b.y);
      if (X < 0 || Y < 0 || X >= innerWidth || Y >= innerHeight) return { err: `${what} is off the screen and cannot be scrolled into it` };
      let doc = e.getRootNode(), hit = doc.elementFromPoint(x, y);
      while (hit?.shadowRoot) { const d = hit.shadowRoot.elementFromPoint(x, y); if (!d || d === hit) break; hit = d; }
      if (!hit || !inside(hit, e)) {
        const c = hit ? `<${hit.tagName.toLowerCase()}${hit.id ? ' id=' + hit.id : ''}${typeof hit.className === 'string' && hit.className ? ' class=' + hit.className.split(' ')[0] : ''}> "${words(hit.innerText).slice(0, 60)}"` : 'nothing that takes clicks';
        return { err: `${what} is covered by ${c}` };
      }
      return { x: X, y: Y, what, tag: e.tagName, type: e.type || '' };
    },
    // makes what takes text ready for it: all of it selected, so that the new text replaces it
    ready: (key, text) => {
      let e;
      if (key === null) {
        e = document.activeElement;
        while (e?.shadowRoot?.activeElement) e = e.shadowRoot.activeElement;
      } else {
        const f = find(key);
        if (f.err) return f;
        e = f.e.tagName === 'LABEL' && f.e.control || f.e;
      }
      const t = e?.tagName;
      if (t === 'SELECT') {
        const want = words(text).toLowerCase();
        const o = [...e.options].find(o => words(o.text).toLowerCase() === want || o.value.toLowerCase() === want);
        if (!o) return { err: `${say(e)} has no choice "${text}"` };
        e.value = o.value;
      } else if (t === 'INPUT' && ['range', 'date', 'time', 'color', 'datetime-local', 'month', 'week'].includes(e.type)) {
        e.value = text;
        if (e.value !== text && e.type !== 'range') return { err: `${say(e)} takes no "${text}"` };
      } else if (t === 'TEXTAREA' || t === 'INPUT' && !['checkbox', 'radio', 'button', 'submit', 'reset', 'file', 'image'].includes(e.type)) {
        if (e.disabled || e.readOnly) return { err: `${say(e)} is ${e.disabled ? 'disabled' : 'read-only'}` };
        e.focus(); e.select();
        return { insert: true };
      } else if (e?.isContentEditable) {
        e.focus(); e.ownerDocument.getSelection().selectAllChildren(e);
        return { insert: true };
      } else return { err: key === null ? 'nothing has the focus to type into: give click too' : `${say(e)} takes no text` };
      e.dispatchEvent(new Event('input', { bubbles: true }));
      e.dispatchEvent(new Event('change', { bubbles: true }));
      return {};
    },
    // fonts and pictures are there
    loaded: () => Promise.race([
      Promise.all([document.fonts.ready, ...[...document.images].filter(i => !i.complete).map(i => new Promise(r => { i.onload = i.onerror = r; }))]).then(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))),
      new Promise(r => setTimeout(r, 2500)),
    ]).then(() => true),
    box: key => {
      const f = find(key, true);
      if (f.err) return f;
      if (!shown(f.e) || !sized(f.e)) return { err: `${say(f.e)} is hidden: there is nothing to picture` };
      const r = rect(f.e);
      return { x: r.x + scrollX, y: r.y + scrollY, w: r.w, h: r.h, what: usable(f.e) ? say(f.e) : `"${words(f.e.innerText).slice(0, 60)}"` };
    },
    // the handles drawn on what is in the window
    marks: on => {
      document.getElementById('zinc-marks')?.remove();
      if (!on) return true;
      const top = document.createElement('div');
      top.id = 'zinc-marks';
      top.style.cssText = 'position:fixed;left:0;top:0;z-index:2147483647;pointer-events:none';
      for (const l of walk().lines) if (Array.isArray(l)) {
        const r = rect(els.get(l[0]));
        if (r.y + r.h < 0 || r.y > innerHeight || r.x + r.w < 0 || r.x > innerWidth) continue;
        const b = document.createElement('div'), n = document.createElement('div');
        b.style.cssText = `position:fixed;left:${r.x}px;top:${r.y}px;width:${r.w}px;height:${r.h}px;outline:2px solid #d0006f`;
        n.textContent = l[0];
        n.style.cssText = `position:fixed;left:${Math.max(0, r.x - 2)}px;top:${Math.max(0, r.y - 14)}px;background:#d0006f;color:#fff;font:bold 13px/14px sans-serif;padding:0 3px`;
        top.append(b, n);
      }
      document.documentElement.append(top);
      return true;
    },
  };
})();
