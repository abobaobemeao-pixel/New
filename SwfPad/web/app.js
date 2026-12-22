'use strict';
const $ = s => document.querySelector(s), $$ = s => [...document.querySelectorAll(s)];
const MAC = /Mac/.test(navigator.platform);
const key = k => k.replace(/Mod/g, MAC ? 'Cmd' : 'Ctrl');
const token = location.hash.slice(1);
let st = {}, scripts = [], units = [], byId = new Map(), byName = new Map(), tabs = [], cur = null;
let edAs, edPc, view = localStorage.view || 'split';
const problems = new Map();

// ------------------------------------------------------------ helpers
function el(tag, attrs = {}, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k.startsWith('on')) e[k] = v; else if (k === 'class') e.className = v; else if (v !== false && v != null) e.setAttribute(k, v === true ? '' : v);
  }
  e.append(...kids.filter(k => k != null && k !== false));
  return e;
}
const icon = n => el('i', { class: 'codicon codicon-' + n });
async function api(cmd, body = {}) {
  let r;
  try {
    r = await fetch('/api/' + cmd, { method: 'POST', headers: { 'X-Token': token }, body: JSON.stringify(body) });
  } catch (e) { throw new Error('SwfPad is not running any more. Start the app again.'); }
  if (!r.ok) throw new Error('This window has expired. Start SwfPad again.');
  const j = await r.json();
  if (j.error) throw new Error(j.error);
  return j;
}
let msgTimer;
function say(text, cls = '') {
  $('#sMsg').textContent = text; $('#sMsg').className = cls;
  clearTimeout(msgTimer); if (cls !== 'bad' && text) msgTimer = setTimeout(() => say(''), 8000);
}
const guard = f => async (...a) => { try { return await f(...a); } catch (e) { say(e.message.split('\n')[0], 'bad'); await alertBox(e.message); } };
const base = p => p.replace(/^.*[/\\]/, '');
const simple = s => s.path.replace(/^.*[./](?=[^./]+$)/, '');

// ------------------------------------------------------------ dialogs
function box(content, onKey) {
  closeBox(); const o = $('#overlay'), before = document.activeElement;
  o.replaceChildren(content); o.hidden = false;
  o.onkeydown = e => { if (e.key === 'Escape') { e.preventDefault(); closeBox(); } else if (onKey) onKey(e); };
  o.onmousedown = e => { if (e.target === o) closeBox(); };
  o.restore = before;
}
function closeBox() {
  const o = $('#overlay'); if (o.hidden) return;
  o.hidden = true; o.replaceChildren(); const d = o.done; o.done = null;
  if (cur) (view === 'pcode' ? edPc : edAs).focus(); else if (o.restore) o.restore.focus();
  if (d) d();
}
function ask({ msg, input, ok = 'OK', cancel = 'Cancel' }) {
  return new Promise(res => {
    let val = null;
    const i = input != null && el('input', { value: input, spellcheck: 'false', 'aria-label': msg });
    const yes = () => { val = i ? i.value : true; closeBox(); };
    const b = el('button', { class: 'primary', onclick: yes }, ok);
    box(el('div', { class: 'box', role: 'dialog' }, el('div', { class: 'msg' }, msg), i,
      el('div', { class: 'btns' }, cancel && el('button', { onclick: closeBox }, cancel), b)),
      e => { if (e.key === 'Enter' && e.target === i) { e.preventDefault(); yes(); } });
    $('#overlay').done = () => res(val);
    (i || b).focus(); if (i) i.select();
  });
}
const alertBox = msg => ask({ msg, cancel: null });

function picker({ placeholder, items, pick, value = '' }) {
  const input = el('input', { placeholder, value, spellcheck: 'false', 'aria-label': placeholder }), list = el('div', { class: 'list' });
  let rows = [], at = 0;
  const go = i => { const r = rows[i]; if (r) { closeBox(); pick(r, input.value); } };
  const mark = () => { [...list.children].forEach((c, i) => c.classList.toggle('on', i === at)); list.children[at]?.scrollIntoView({ block: 'nearest' }); };
  const draw = () => {
    rows = items(input.value); at = 0;
    list.replaceChildren(...rows.map((r, i) => el('div', { class: 'row', onclick: () => go(i) }, icon(r.icon || 'symbol-class'), el('span', {}, r.label), r.detail && el('small', {}, r.detail))));
    if (!rows.length) list.append(el('p', { class: 'note' }, 'No match')); mark();
  };
  input.oninput = draw;
  box(el('div', { class: 'box' }, input, list), e => {
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') { e.preventDefault(); at = Math.max(0, Math.min(rows.length - 1, at + (e.key === 'ArrowDown' ? 1 : -1))); mark(); }
    else if (e.key === 'Enter') { e.preventDefault(); go(at); }
  });
  draw(); input.focus(); input.setSelectionRange(value.length, value.length);
}
function fuzzy(q, s) { // higher is better, -1 is no match
  const l = s.toLowerCase(), at = l.lastIndexOf(q);
  if (at >= 0) return 1000 - l.length + (at === Math.max(l.lastIndexOf('.'), l.lastIndexOf('/')) + 1 ? 500 : 0) + (l.endsWith(q) ? 300 : 0);
  let i = 0, score = 0, last = -2;
  for (const c of q) { const p = l.indexOf(c, i); if (p < 0) return -1; score += p === last + 1 ? 5 : /[A-Z]/.test(s[p]) || /[./_]/.test(s[p - 1] || '.') ? 4 : 0; last = p; i = p + 1; }
  return score;
}
function quick(value = '') {
  if (value.startsWith('>')) return commandsBox();
  picker({
    placeholder: 'Class name, optionally with :line. Type > for commands', value,
    items: v => {
      if (v.startsWith('>')) { setTimeout(commandsBox); return []; }
      const q = v.replace(/:\d*$/, '').trim().toLowerCase();
      if (!q) return [...tabs].reverse().map(t => ({ id: t.id, label: simple(t), detail: t.path }));
      return scripts.map(s => ({ s, n: fuzzy(q, s.path) })).filter(x => x.n >= 0).sort((a, b) => b.n - a.n).slice(0, 60)
        .map(({ s }) => ({ id: s.id, label: simple(s), detail: s.path + (s.unit ? '  (' + units[s.unit] + ')' : '') }));
    },
    pick: (r, v) => openTab(r.id, { line: +(v.match(/:(\d+)$/) || [])[1] || 0 })
  });
}
function commandsBox() {
  picker({
    placeholder: 'Command', items: v => Object.entries(commands).filter(([, c]) => c.label && fuzzy(v.replace('>', '').trim().toLowerCase(), c.label) >= 0)
      .map(([id, c]) => ({ id, label: c.label, detail: key(c.key || ''), icon: 'chevron-right' })),
    pick: r => commands[r.id].run()
  });
}
const openDialog = guard(async (path = localStorage.dir || '') => {
  let d;
  try { d = await api('ls', { path }); } catch (e) { if (!path || path === st.home) throw e; d = await api('ls', { path: st.home }); }
  localStorage.dir = d.path;
  const jump = (label, p) => el('button', { onclick: () => openDialog(p) }, label);
  const inp = el('input', { value: d.path, spellcheck: 'false', 'aria-label': 'Path' });
  box(el('div', { class: 'box', role: 'dialog' },
    el('header', {}, el('b', {}, 'Open SWF'), el('span', { class: 'grow' }), jump('Home', st.home), jump('Downloads', st.home + '/Downloads'), jump('Desktop', st.home + '/Desktop'), st.mac && jump('Applications', '/Applications')),
    inp, el('div', { class: 'list' }, d.parent && el('div', { class: 'row', onclick: () => openDialog(d.parent) }, icon('arrow-up'), el('span', {}, '..')),
      ...d.items.map(i => el('div', { class: 'row', onclick: () => i.dir ? openDialog(i.path) : openFile(i.path) }, icon(i.dir ? 'folder' : 'file-media'), el('span', {}, i.name), !i.dir && el('small', {}, (i.size / 1048576).toFixed(1) + ' MB'))),
      !d.items.length && el('p', { class: 'note' }, 'No folders or SWF files here'))),
    e => { if (e.key === 'Enter' && e.target === inp) { e.preventDefault(); /\.swf$/i.test(inp.value) ? openFile(inp.value) : openDialog(inp.value); } });
  inp.focus();
});

// ------------------------------------------------------------ files and tree
async function mayLeave() {
  if (!tabs.some(dirty) && !st.unbuilt) return true;
  return await ask({ msg: 'You have changes that are not in a built SWF yet. Opening another file discards them.', ok: 'Discard and open' });
}
const openFile = guard(async path => {
  closeBox(); if (!await mayLeave()) return;
  say('Opening ' + base(path) + '...'); setState(await api('open', { path })); await loaded();
});
async function loaded() {
  tabs.forEach(t => { t.as.dispose(); t.pc?.model.dispose(); }); tabs = []; problems.clear(); expanded.clear(); $('#filter').value = ''; $('#q').value = ''; $('#hits').replaceChildren(); $('#sinfo').textContent = '';
  activate(null); await loadTree(); drawProblems(); say(scripts.length + ' scripts loaded', 'ok'); pollIndex();
}
function setState(s) {
  st = s; const name = s.name || '';
  document.title = name ? name + ' - SwfPad' : 'SwfPad';
  $('#title').textContent = name ? name + (s.unbuilt ? '  (changes not built)' : '') : 'No SWF open';
  $('#sFile').textContent = name ? (s.unbuilt ? s.changed.length + ' changed, not built' : s.changed.length ? 'Built: ' + base(s.output) : 'No changes') : '';
  $('#sKind').textContent = name ? 'ActionScript ' + (s.as3 ? '3' : '1/2') + (s.air ? ', AIR' : '') : '';
  $$('[data-cmd=save],[data-cmd=build],[data-cmd=run]').forEach(b => b.disabled = !name); $('[data-cmd=newClass]').disabled = !s.as3;
}
async function loadTree() {
  const t = await api('tree'); units = t.units;
  scripts = t.scripts.map(([id, path, unit, as3]) => ({ id, path, unit, as3 }));
  byId = new Map(scripts.map(s => [s.id, s])); byName = new Map();
  scripts.forEach(s => { const n = simple(s); byName.has(n) ? byName.get(n).push(s) : byName.set(n, [s]); });
  drawTree();
}
const expanded = new Set();
function drawTree() {
  const q = $('#filter').value.trim().toLowerCase(), box = $('#tree'), changed = new Set(st.changed || []), top = box.scrollTop;
  if (!st.name) { box.replaceChildren(el('p', { class: 'note' }, 'Open a SWF to see its classes.')); return; }
  const leaf = (s, depth, label) => el('div', { class: 'row' + (cur?.id === s.id ? ' on' : '') + (changed.has(s.id) ? ' mod' : ''), role: 'treeitem', title: s.path, style: `padding-left:${10 + depth * 14}px`, onclick: () => openTab(s.id) },
    icon('symbol-class'), el('span', {}, label), changed.has(s.id) && el('em', {}, 'M'));
  if (q) {
    const f = scripts.filter(s => s.path.toLowerCase().includes(q));
    box.replaceChildren(...f.slice(0, 400).map(s => leaf(s, 0, s.path)), f.length > 400 || !f.length ? el('p', { class: 'note' }, f.length ? `${f.length - 400} more. Type more letters.` : 'No match') : '');
    return;
  }
  const root = new Map();
  for (const s of scripts) {
    const parts = s.path.split(s.as3 ? '.' : '/'); if (units.length > 1) parts.unshift(units[s.unit] || st.name);
    let n = root; for (const p of parts.slice(0, -1)) { if (!(n.get('/' + p) instanceof Map)) n.set('/' + p, new Map()); n = n.get('/' + p); }
    n.set(s.id, [parts.at(-1), s]);
  }
  const out = [], walk = (m, depth, pre) => {
    const dirs = [], files = [];
    for (const [k, v] of m) (v instanceof Map ? dirs : files).push([k, v]);
    dirs.sort((a, b) => a[0].localeCompare(b[0])).forEach(([k, v]) => {
      const p = pre + k, open = expanded.has(p);
      out.push(el('div', { class: 'row', role: 'treeitem', 'aria-expanded': String(open), style: `padding-left:${10 + depth * 14}px`, onclick: () => { open ? expanded.delete(p) : expanded.add(p); drawTree(); } }, icon(open ? 'chevron-down' : 'chevron-right'), el('span', {}, k.slice(1))));
      if (open) walk(v, depth + 1, p);
    });
    files.sort((a, b) => a[1][0].localeCompare(b[1][0])).forEach(([, [label, s]]) => out.push(leaf(s, depth, label)));
  };
  if (root.size === 1 && [...root.values()][0] instanceof Map) expanded.add([...root.keys()][0]);
  walk(root, 0, ''); box.replaceChildren(...out); box.scrollTop = top;
}
async function pollIndex() {
  try {
    const s = await api('state'); if (s.file !== st.file) return;
    $('#sIndex').textContent = s.indexing ? `Preparing search ${Math.floor(100 * s.indexed / s.count)}%` : '';
    if (s.indexing) setTimeout(pollIndex, 700);
  } catch (e) { }
}

// ------------------------------------------------------------ tabs
const asDirty = t => t.as.getAlternativeVersionId() !== t.asSaved, pcDirty = t => !!t.pc && t.pc.model.getAlternativeVersionId() !== t.pc.saved;
const dirty = t => asDirty(t) || pcDirty(t);
function cleanAs(t, text) { if (text != null && text !== t.as.getValue()) t.as.setValue(text); t.asSaved = t.as.getAlternativeVersionId(); }

const openTab = guard(async (id, at = {}) => {
  let t = tabs.find(x => x.id === id);
  if (!t) {
    const s = byId.get(id); if (!s) throw new Error('This script no longer exists.');
    const r = await api('source', { id }); t = tabs.find(x => x.id === id);
    if (!t) {
      t = { id, path: s.path, unit: s.unit, as3: s.as3, editable: r.editable, methods: r.methods, rev: r.rev, as: model(r.text, 'as3') };
      t.asSaved = t.as.getAlternativeVersionId(); t.as.onDidChangeContent(refreshDirty); tabs.push(t);
    }
  }
  if (at.method != null) t.want = at.methodName;
  activate(t);
  if (at.pcode) { if (view === 'as') setView('split'); await loadPc(t); reveal(edPc, at); } else if (at.line) { if (view === 'pcode') setView('split'); reveal(edAs, at); }
});
function reveal(ed, { line, col = 1, len = 0 }) {
  line = Math.min(line, ed.getModel().getLineCount());
  ed.setSelection({ startLineNumber: line, startColumn: col, endLineNumber: line, endColumn: col + len }); ed.revealLineInCenter(line); ed.focus();
}
function activate(t) {
  if (cur) cur.asView = edAs.saveViewState();
  cur = t; $('#editors').hidden = !t; $('#welcome').hidden = !!t;
  if (!t) { edAs.setModel(null); edPc.setModel(null); drawWelcome(); drawTabs(); drawTree(); $('#sPos').textContent = ''; return; }
  edAs.setModel(t.as); if (t.asView) edAs.restoreViewState(t.asView);
  edPc.setModel(t.pc ? t.pc.model : null);
  drawTabs(); drawTree(); setView(view); (view === 'pcode' ? edPc : edAs).focus();
}
function drawTabs() {
  $('#tabs').replaceChildren(...tabs.map(t => el('div', { class: 'tab' + (t === cur ? ' on' : '') + ((problems.get(t.id) || []).some(p => p.severity === 'error') ? ' bad' : ''), role: 'tab', title: t.path, onclick: () => activate(t), onauxclick: e => e.button === 1 && closeTab(t) },
    simple(t), dirty(t) ? el('span', { class: 'dot', title: 'Not saved' }) : el('button', { title: 'Close', onclick: e => { e.stopPropagation(); closeTab(t); } }, icon('close')))));
  $('#tabs .on')?.scrollIntoView({ block: 'nearest', inline: 'nearest' });
}
const closeTab = guard(async t => {
  if (!t) return; if (dirty(t) && !await ask({ msg: `Discard your unsaved edits in ${simple(t)}?`, ok: 'Discard' })) return;
  const i = tabs.indexOf(t); tabs.splice(i, 1); problems.delete(t.id); drawProblems();
  if (t === cur) activate(tabs[Math.min(i, tabs.length - 1)] || null); else drawTabs();
  t.as.dispose(); t.pc?.model.dispose();
});
function refreshDirty() { drawTabs(); locks(); }
/** One side is locked while the other has unsaved edits, because both describe the same code. */
function locks() {
  const t = cur; if (!t) return; const a = asDirty(t), p = pcDirty(t);
  edAs.updateOptions({ readOnly: !t.editable || p }); edPc.updateOptions({ readOnly: a }); $('#method').disabled = p;
  $('#asInfo').textContent = !t.editable ? 'Read only: this script has several public definitions. Edit its P-code instead.' : p ? 'Locked until you save or undo the P-code edit' : t.path;
  $('#pcInfo').textContent = a ? 'Locked until you save or undo the ActionScript edit' : p ? 'Edited' : '';
}

// ------------------------------------------------------------ P-code side
function methodAtCursor(t) {
  const pos = edAs.getPosition(); if (!pos || edAs.getModel() !== t.as) return null;
  for (let l = pos.lineNumber; l > 0; l--) {
    const m = t.as.getLineContent(l).match(/\bfunction\s+((?:get|set)\s+)?([\w$]+)\s*\(/);
    if (m) { const n = (m[1] ? m[1].trim() + ' ' : '') + m[2]; return t.methods.find(x => x.name === n || x.name === 'constructor ' + n)?.name; }
  }
  return null;
}
async function loadPc(t = cur) {
  if (!t || view === 'as' || !t.methods.length || pcDirty(t)) { if (t === cur) locks(); return; }
  const name = t.want || methodAtCursor(t) || t.pc?.name || (t.methods.find(m => m.line) || t.methods[0]).name;
  if (t.pc && t.pc.name === name && t.pc.rev === st.rev) { t.want = null; if (t === cur) drawMethods(t); return; }
  if (t.load?.name === name && t.load.rev === st.rev) return t.load.done;
  const load = t.load = { name, rev: st.rev };
  load.done = fetchPc(t, load).finally(() => { if (t.load === load) t.load = null; });
  return load.done;
}
async function fetchPc(t, load) {
  if (t.rev !== st.rev) { const r = await api('source', { id: t.id }); t.methods = r.methods; t.rev = r.rev; }
  const m = t.methods.find(x => x.name === load.name) || t.methods[0], r = await api('pcode', { id: t.id, method: m.index });
  if (t.load !== load || t.as.isDisposed() || pcDirty(t)) return; // a newer request took over
  if (!t.pc) { t.pc = { model: model('', 'pcode') }; t.pc.model.onDidChangeContent(refreshDirty); }
  Object.assign(t.pc, { name: m.name, index: m.index, rev: r.rev }); t.want = null;
  t.pc.saved = -1; t.pc.model.setValue(r.text); t.pc.saved = t.pc.model.getAlternativeVersionId();
  if (t === cur) { edPc.setModel(t.pc.model); drawMethods(t); mark(t); } refreshDirty();
}
function drawMethods(t) {
  $('#method').replaceChildren(...t.methods.map(m => el('option', { value: m.name, selected: m.name === t.pc?.name }, (m.static && !/initializer/.test(m.name) ? 'static ' : '') + m.name))); locks();
}
let follow;
function followCursor() { clearTimeout(follow); follow = setTimeout(() => { if (cur && view !== 'as' && edAs.hasTextFocus() && !dirty(cur) && methodAtCursor(cur) && methodAtCursor(cur) !== cur.pc?.name) loadPc().catch(() => { }); }, 200); }
function setView(v) {
  view = localStorage.view = v; $$('#view button').forEach(b => b.classList.toggle('on', b.dataset.view === v));
  $('#paneAs').hidden = v === 'pcode'; $('#panePc').hidden = v === 'as'; $('#g2').hidden = v !== 'split';
  if (cur) { locks(); guard(loadPc)(); }
}

// ------------------------------------------------------------ save, build, run
async function saveTab(t) {
  if (!dirty(t)) return true;
  const pc = pcDirty(t); say('Compiling ' + simple(t) + '...');
  let r;
  if (pc) {
    if (t.pc.rev !== st.rev) { // another class was compiled meanwhile, so the numbering may have moved
      if (/\bnew(function|class)\b/.test(t.pc.model.getValue())) throw new Error('Another script was compiled since you opened this P-code, and it refers to code by number. Copy your edit, undo it, reopen the method and paste the edit.');
      const s = await api('source', { id: t.id }), m = s.methods.find(x => x.name === t.pc.name); if (!m) throw new Error('This method no longer exists.');
      t.methods = s.methods; t.pc.index = m.index; t.pc.rev = t.rev = s.rev;
    }
    r = await api('assemble', { id: t.id, method: t.pc.index, text: t.pc.model.getValue(), rev: t.pc.rev });
  } else r = await api('compile', { id: t.id, text: t.as.getValue() });
  problems.set(t.id, r.problems.map(p => ({ ...p, pcode: pc, method: t.pc?.name, path: t.path })));
  setState(r.state);
  if (r.ok) {
    t.methods = r.methods; t.rev = r.rev;
    if (pc) { t.pc.saved = t.pc.model.getAlternativeVersionId(); cleanAs(t, r.text); } else cleanAs(t);
    await loadPc(t);
  }
  mark(t); drawProblems(); drawTabs(); drawTree(); locks();
  const w = r.problems.length;
  if (!r.ok) { showPanel('problems'); say(`${simple(t)} was not compiled: ${r.problems[0].message}`, 'bad'); }
  else say(simple(t) + ' compiled into the SWF' + (w ? `, ${w} warning${w > 1 ? 's' : ''}` : ''), 'ok');
  if (w) showPanel('problems');
  return r.ok;
}
function mark(t) {
  const list = problems.get(t.id) || [];
  for (const [model, pc] of [[t.as, false], [t.pc?.model, true]]) if (model) monaco.editor.setModelMarkers(model, 'swfpad', list.filter(p => p.pcode === pc && (!pc || p.method === t.pc.name)).map(p => {
    const l = Math.min(p.line, model.getLineCount());
    return { message: p.message, severity: p.severity === 'error' ? 8 : 4, startLineNumber: l, endLineNumber: l, startColumn: model.getLineFirstNonWhitespaceColumn(l) || 1, endColumn: model.getLineMaxColumn(l) };
  }));
}
function drawProblems() {
  const all = [...problems].flatMap(([id, l]) => l.map(p => ({ id, ...p }))); $('#pcount').textContent = all.length || '';
  $('#problems').replaceChildren(...(all.length ? all.map(p => el('div', { class: 'problem ' + p.severity, onclick: () => openTab(p.id, { line: p.line, pcode: p.pcode, method: 0, methodName: p.method }) }, icon(p.severity === 'error' ? 'error' : 'warning'), el('span', {}, p.message), el('small', {}, `${p.path}:${p.line}${p.pcode ? ' (P-code of ' + p.method + ')' : ''}`)))
    : [el('p', { class: 'note' }, 'No problems found.')]));
}
/** Runs compile, build and undo strictly one after another, in the order they were asked for. */
let queue = Promise.resolve();
const inTurn = f => (...a) => { const p = queue.then(() => f(...a)); queue = p.catch(() => { }); return p; };
const once = f => guard(inTurn(f));
async function saveAll() { for (const t of tabs.filter(dirty)) if (!await saveTab(t)) { activate(t); return false; } return true; }
const doBuild = async path => {
  if (!st.name || !await saveAll()) return false;
  say('Building...'); const s = await api('build', { path: path || '' }); setState(s);
  say(`Built ${s.output} (${(s.size / 1048576).toFixed(2)} MB)`, 'ok'); return true;
};
const doRun = async () => { if (!await saveAll()) return; say('Starting...'); setState(await api('run')); $('#output').textContent = ''; showPanel('output'); say('Running'); pollOutput(0, ++outJob); };
let outJob = 0;
async function pollOutput(from, job) {
  if (job !== outJob) return; const r = await api('output', { from }), o = $('#output');
  if (job !== outJob) return;
  if (r.lines.length) { const end = o.scrollHeight - o.scrollTop - o.clientHeight < 30; o.append(r.lines.join('\n') + '\n'); if (end) o.scrollTop = o.scrollHeight; }
  $('#stop').hidden = !r.running; if (r.running || r.lines.length) setTimeout(() => pollOutput(r.next, job).catch(() => { }), 300);
}
function showPanel(p) {
  if (p === false) { $('#panel').hidden = $('#g3').hidden = true; return; }
  $('#panel').hidden = $('#g3').hidden = false; if (!p) return;
  $('#problems').hidden = p !== 'problems'; $('#output').hidden = p !== 'output'; $$('[data-panel]').forEach(b => b.classList.toggle('on', b.dataset.panel === p));
}
/** Rereads open tabs after an undo changed code behind them. */
async function reloadTabs() {
  await loadTree();
  for (const t of [...tabs]) {
    if (!byId.has(t.id)) { tabs.splice(tabs.indexOf(t), 1); problems.delete(t.id); if (t === cur) activate(tabs[0] || null); t.as.dispose(); t.pc?.model.dispose(); continue; }
    const r = await api('source', { id: t.id }); t.methods = r.methods; t.rev = r.rev; cleanAs(t, r.text); problems.delete(t.id); mark(t);
    if (t.pc) t.pc.saved = t.pc.model.getAlternativeVersionId();
  }
  drawTabs(); drawProblems(); await loadPc();
}

// ------------------------------------------------------------ search
const opts = { matchCase: false, word: false, regex: false }; let pcodeSearch = false, searchTimer, searchJob = 0;
async function runSearch() {
  const q = $('#q').value, n = ++searchJob, box = $('#hits'); box.replaceChildren(); $('#sinfo').textContent = '';
  if (!q || !st.name) { if (st.name) api('search', { q: '' }).catch(() => { }); return; }
  let job; try { ({ job } = await api('search', { q, pcode: pcodeSearch, ...opts })); } catch (e) { $('#sinfo').textContent = e.message; return; }
  let from = 0; const groups = new Map();
  while (n === searchJob) {
    const r = await api('hits', { job, from }); if (r.gone || n !== searchJob) return; from += r.hits.length;
    for (const h of r.hits) {
      let g = groups.get(h.id);
      if (!g) { g = { n: 0, count: el('small', {}), body: el('div') }; groups.set(h.id, g); const head = el('div', { class: 'row', style: 'padding-left:8px', title: h.path, onclick: () => { g.body.hidden = !g.body.hidden; head.firstChild.className = 'codicon codicon-chevron-' + (g.body.hidden ? 'right' : 'down'); } }, icon('chevron-down'), el('span', {}, h.path), g.count); box.append(head, g.body); }
      g.count.textContent = ++g.n; const lead = h.text.length - h.text.trimStart().length, i = Math.min(60, h.col - 1);
      g.body.append(el('div', { class: 'hit', title: `Line ${h.line}` + (h.pcode ? ' in ' + h.methodName : ''), onclick: () => openTab(h.id, h) }, h.text.slice(Math.min(lead, i), i), el('mark', {}, h.text.slice(i, i + h.len)), h.text.slice(i + h.len)));
    }
    $('#sinfo').textContent = `${from}${r.capped ? '+' : ''} results in ${groups.size} scripts` + (r.finished ? r.capped ? '. Narrow the search to see the rest.' : '' : `, searching ${Math.floor(100 * r.done / r.total)}%`);
    if (r.finished) return; await new Promise(f => setTimeout(f, 150));
  }
}
function side(name) {
  $('#side').hidden = $('#g1').hidden = false; $('#explorer').hidden = name !== 'explorer'; $('#search').hidden = name !== 'search';
  $$('#activity [data-side]').forEach(b => b.classList.toggle('on', b.dataset.side === name));
  if (name === 'search') { const s = cur && edAs.hasTextFocus() && edAs.getModel().getValueInRange(edAs.getSelection()); if (s && !s.includes('\n')) { $('#q').value = s; runSearch(); } $('#q').focus(); $('#q').select(); }
}

// ------------------------------------------------------------ commands
const commands = {
  open: { label: 'Open SWF...', key: 'Mod+O', run: () => openDialog() },
  quick: { label: 'Go to class...', key: 'Mod+P', run: () => st.name ? quick() : openDialog() },
  save: { label: 'Save: compile this script into the SWF', key: 'Mod+S', run: once(async () => { if (cur) { if (dirty(cur)) await saveTab(cur); else say('Nothing to save here'); } }) },
  build: { label: 'Build SWF', key: 'Mod+Shift+B', run: once(() => doBuild()) },
  buildAs: { label: 'Build SWF as...', run: guard(async () => { if (!st.name) return; const p = await ask({ msg: 'Save the new SWF as', input: st.output, ok: 'Build' }); if (p) await inTurn(() => doBuild(p))(); }) },
  run: { label: 'Build and run with the AIR SDK', key: 'F5', run: once(doRun) },
  stop: { label: 'Stop the running app', run: guard(() => api('stop')) },
  reveal: { label: 'Show the built SWF in Finder', run: guard(() => api('reveal')) },
  search: { label: 'Search all scripts', key: 'Mod+Shift+F', run: () => side('search') },
  explorer: { label: 'Show explorer', key: 'Mod+Shift+E', run: () => side('explorer') },
  symbol: { label: 'Go to method in this class', key: 'Mod+Shift+O', run: () => { edAs.focus(); edAs.trigger('', 'editor.action.quickOutline'); } },
  newClass: { label: 'New class...', run: guard(async () => { const n = await ask({ msg: 'Full name of the new class', input: 'game.DebugPanel', ok: 'Create' }); if (!n) return; await inTurn(async () => { if (!await saveAll()) return; const r = await api('addClass', { name: n }); setState(r); await loadTree(); await openTab(r.id); say(n + ' added', 'ok'); })(); }) },
  undoCompile: { label: 'Undo the last compile', run: guard(async () => { if (!st.undo) { say('Nothing to undo'); return; } if (!await ask({ msg: `Undo this compile: ${st.undo}?` + (tabs.some(dirty) ? '\nUnsaved edits in open tabs are discarded too.' : ''), ok: 'Undo it' })) return; await inTurn(async () => { const r = await api('undo'); setState(r); await reloadTabs(); say('Undone: ' + r.undone, 'ok'); })(); }) },
  split: { label: 'Toggle split view', key: 'Mod+\\', run: () => setView(view === 'split' ? 'as' : 'split') },
  sidebar: { label: 'Toggle sidebar', key: 'Mod+B', run: () => { $('#side').hidden = $('#g1').hidden = !$('#side').hidden; } },
  panel: { label: 'Toggle bottom panel', key: 'Mod+J', run: () => showPanel($('#panel').hidden ? undefined : false) },
  close: { label: 'Close tab', key: 'Mod+W', run: () => closeTab(cur) },
  collapse: { run: () => { expanded.clear(); drawTree(); } }, commands: { key: 'Mod+Shift+P', run: commandsBox }
};
function goToClass(word) {
  const l = byName.get(word); if (!l) { say(`No class named ${word} in this SWF`); return; }
  openTab((l.find(s => s.unit === cur?.unit) || l[0]).id);
}
function drawWelcome() {
  const w = $('#welcome');
  if (st.name) { w.replaceChildren(el('h1', {}, st.name), el('p', {}, `${scripts.length || st.count} scripts. Pick one on the left, or press ${key('Mod+P')} and type part of its name.`), shortcuts()); return; }
  w.replaceChildren(el('h1', {}, 'Open a SWF to start'), el('p', {}, 'Edit its ActionScript or P-code, then build a new SWF. The original file is never changed. You can also drop a file here.'),
    el('button', { class: 'primary go', onclick: () => openDialog() }, icon('folder-opened'), 'Open SWF'),
    ...(st.recent?.length ? [el('h3', {}, 'Recent'), ...st.recent.map(p => el('button', { class: 'rec', onclick: () => openFile(p), title: p }, icon('file-media'), base(p), el('small', {}, p.slice(0, -base(p).length))))] : []));
}
const shortcuts = () => el('dl', {}, ...['quick', 'search', 'save', 'build', 'run', 'commands'].flatMap(c => [el('dt', {}, key(commands[c].key)), el('dd', { style: 'margin:0' }, commands[c].label || 'All commands')]));

// ------------------------------------------------------------ editor setup
const model = (text, lang) => { const m = monaco.editor.createModel(text, lang); m.updateOptions({ bracketColorizationOptions: { enabled: false, independentColorPoolPerBracketType: false } }); return m; };
function languages() {
  const names = 'break case catch class const continue default delete do dynamic each else extends false final finally for function get if implements import in include instanceof interface internal is as namespace native new null override package private protected public return set static super switch this throw true try typeof undefined use var void while with NaN Infinity'.split(' ');
  monaco.languages.register({ id: 'as3' }); monaco.languages.register({ id: 'pcode' });
  monaco.languages.setLanguageConfiguration('as3', { comments: { lineComment: '//', blockComment: ['/*', '*/'] }, brackets: [['{', '}'], ['[', ']'], ['(', ')']], autoClosingPairs: [{ open: '{', close: '}' }, { open: '[', close: ']' }, { open: '(', close: ')' }, { open: '"', close: '"', notIn: ['string'] }], wordPattern: /[A-Za-z_$][\w$]*/ });
  monaco.languages.setMonarchTokensProvider('as3', { keywords: names, types: ['int', 'uint', 'Number', 'String', 'Boolean', 'Array', 'Object', 'Vector', 'Function', 'Class', 'XML'], tokenizer: {
    root: [[/\/\/.*$/, 'comment'], [/\/\*/, 'comment', '@c'], [/§.*?§/, 'identifier'], [/[a-zA-Z_$][\w$]*(?=\s*\()/, { cases: { '@keywords': 'keyword', '@default': 'function' } }], [/[A-Z][\w$]*/, 'type'], [/[a-z_$][\w$]*/, { cases: { '@keywords': 'keyword', '@types': 'type', '@default': 'identifier' } }],
      [/0x[\da-fA-F]+|\d+(\.\d+)?([eE][-+]?\d+)?/, 'number'], [/"/, 'string', '@s'], [/'/, 'string', '@q'], [/[{}()[\]]/, '@brackets'], [/[-+*/%=<>!&|^~?:]+/, 'operator']],
    c: [[/\*\//, 'comment', '@pop'], [/./, 'comment']], s: [[/\\./, 'string.escape'], [/"/, 'string', '@pop'], [/[^\\"]+/, 'string']], q: [[/\\./, 'string.escape'], [/'/, 'string', '@pop'], [/[^\\']+/, 'string']] } });
  monaco.languages.setLanguageConfiguration('pcode', { comments: { lineComment: ';' }, brackets: [['(', ')'], ['[', ']']], wordPattern: /[A-Za-z_$][\w$]*/ });
  monaco.languages.setMonarchTokensProvider('pcode', { tokenizer: { root: [[/;.*$/, 'comment'], [/^\s*[\w]+:/, 'label'], [/^(\s*)(method|body|code|end|trait|try|name|flag|param|returns|maxstack|localcount|initscopedepth|maxscopedepth|metadata|optional|paramname)\b/, ['', 'type']], [/^(\s*)([A-Za-z_]\w*)/, ['', 'keyword']], [/"/, 'string', '@s'], [/\b[A-Z]\w*(?=\()/, 'function'], [/\bofs\w+/, 'label'], [/-?\b\d+(\.\d+)?\b/, 'number'], [/\b(true|false|null)\b/, 'keyword']], s: [[/\\./, 'string.escape'], [/"/, 'string', '@pop'], [/[^\\"]+/, 'string']] } });
  const kind = monaco.languages.CompletionItemKind, range = (m, p) => { const w = m.getWordUntilPosition(p); return { startLineNumber: p.lineNumber, endLineNumber: p.lineNumber, startColumn: w.startColumn, endColumn: w.endColumn }; };
  monaco.languages.registerCompletionItemProvider('as3', { provideCompletionItems: (m, p) => ({ suggestions: [...[...byName.keys()].filter(n => /^[\w$]+$/.test(n)).map(n => ({ label: n, kind: kind.Class, insertText: n, detail: byName.get(n)[0].path, range: range(m, p) })), ...names.map(n => ({ label: n, kind: kind.Keyword, insertText: n, range: range(m, p) }))] }) });
  let ops; monaco.languages.registerCompletionItemProvider('pcode', { provideCompletionItems: async (m, p) => { ops = ops || (await api('opcodes')).opcodes; return { suggestions: ops.map(n => ({ label: n, kind: kind.Function, insertText: n, range: range(m, p) })) }; } });
  monaco.languages.registerDocumentSymbolProvider('as3', { provideDocumentSymbols: m => m.getLinesContent().flatMap((l, i) => { const f = l.match(/\bfunction\s+((?:[gs]et\s+)?[\w$]+)/), r = { startLineNumber: i + 1, endLineNumber: i + 1, startColumn: 1, endColumn: l.length + 1 }; return f ? [{ name: f[1], detail: '', kind: monaco.languages.SymbolKind.Method, tags: [], range: r, selectionRange: r }] : []; }) });
  monaco.editor.defineTheme('swfpad', { base: 'vs-dark', inherit: true, colors: { 'editor.background': '#1c1e24', 'editorLineNumber.foreground': '#5a606c', 'editorCursor.foreground': '#f0883e', 'focusBorder': '#f0883e' }, rules: [
    { token: 'keyword', foreground: 'f0883e' }, { token: 'type', foreground: '79b8ff' }, { token: 'function', foreground: 'e6cf8b' }, { token: 'string', foreground: '7ec699' }, { token: 'string.escape', foreground: 'a5e0bb' }, { token: 'number', foreground: 'd2a8ff' }, { token: 'comment', foreground: '828997', fontStyle: 'italic' }, { token: 'label', foreground: 'ff9fb0' }, { token: 'operator', foreground: 'b6bcc8' }] });
}
function setup() {
  languages();
  const o = { theme: 'swfpad', automaticLayout: true, fontSize: 13, minimap: { enabled: false }, scrollBeyondLastLine: false, smoothScrolling: true, bracketPairColorization: { enabled: false }, renderWhitespace: 'none', tabSize: 3, insertSpaces: true, detectIndentation: false, fixedOverflowWidgets: true, unicodeHighlight: { ambiguousCharacters: false } };
  edAs = monaco.editor.create($('#edAs'), { ...o, model: null }); edPc = monaco.editor.create($('#edPc'), { ...o, model: null, folding: false });
  edAs.onDidChangeCursorPosition(e => { $('#sPos').textContent = `Ln ${e.position.lineNumber}, Col ${e.position.column}`; followCursor(); });
  edPc.onDidChangeCursorPosition(e => { if (edPc.hasTextFocus()) $('#sPos').textContent = `Ln ${e.position.lineNumber}, Col ${e.position.column}`; });
  edAs.addAction({ id: 'class', label: 'Go to Class', keybindings: [monaco.KeyCode.F12], contextMenuGroupId: 'navigation', run: ed => { const w = ed.getModel().getWordAtPosition(ed.getPosition()); if (w) goToClass(w.word); } });
  edAs.onMouseDown(e => { if ((MAC ? e.event.metaKey : e.event.ctrlKey) && e.target.position) { const w = edAs.getModel().getWordAtPosition(e.target.position); if (w && byName.has(w.word)) { e.event.preventDefault(); goToClass(w.word); } } });

  document.addEventListener('click', e => {
    const b = e.target.closest('button'); if (!b) return; const d = b.dataset;
    if (d.cmd) commands[d.cmd].run(); else if (d.view) setView(d.view); else if (d.side) (!$('#side').hidden && b.classList.contains('on')) ? commands.sidebar.run() : side(d.side); else if (d.panel) showPanel(d.panel);
    else if (d.opt) { opts[d.opt] = !opts[d.opt]; b.classList.toggle('on', opts[d.opt]); runSearch(); } else if (d.pcode) { pcodeSearch = d.pcode === '1'; $$('#where button').forEach(x => x.classList.toggle('on', x === b)); runSearch(); }
  });
  $$('[data-cmd]').forEach(b => { const c = commands[b.dataset.cmd]; if (c.key) b.title += ` (${key(c.key)})`; });
  $('#filter').oninput = drawTree; $('#q').oninput = () => { clearTimeout(searchTimer); searchTimer = setTimeout(runSearch, 250); }; $('#q').onkeydown = e => { if (e.key === 'Enter') { clearTimeout(searchTimer); runSearch(); } };
  $('#method').onchange = e => { cur.want = e.target.value; guard(loadPc)(); };
  const map = Object.values(commands).filter(c => c.key).map(c => { const p = c.key.split('+'); return { run: c.run, k: p.at(-1).toLowerCase(), mod: p.includes('Mod'), shift: p.includes('Shift') }; });
  map.push({ run: commands.run.run, k: 'r', mod: true, shift: false });
  window.addEventListener('keydown', e => {
    if (e.altKey || (MAC && e.ctrlKey)) return;
    const h = map.find(m => m.k === e.key.toLowerCase() && m.mod === (MAC ? e.metaKey : e.ctrlKey) && m.shift === e.shiftKey);
    if (h) { e.preventDefault(); e.stopPropagation(); if (!e.repeat && ($('#overlay').hidden || !$('#overlay .btns'))) h.run(); }
  }, true);
  const drag = (g, f) => $(g).onpointerdown = e => { e.preventDefault(); $(g).setPointerCapture(e.pointerId); $(g).onpointermove = f; $(g).onpointerup = () => $(g).onpointermove = null; };
  drag('#g1', e => $('#side').style.width = Math.max(180, Math.min(innerWidth * .6, e.clientX - 44)) + 'px');
  drag('#g2', e => { const r = $('#editors').getBoundingClientRect(), p = Math.max(.15, Math.min(.85, (e.clientX - r.left) / r.width)); $('#paneAs').style.flex = `1 1 ${p * 100}%`; $('#panePc').style.flex = `1 1 ${100 - p * 100}%`; });
  drag('#g3', e => $('#panel').style.height = Math.max(70, Math.min(innerHeight * .7, innerHeight - e.clientY - 24)) + 'px');
  addEventListener('beforeunload', e => { if (tabs.some(dirty)) e.preventDefault(); });
  addEventListener('dragover', e => { e.preventDefault(); if (e.dataTransfer.types.includes('Files')) document.body.classList.add('drop'); });
  addEventListener('dragleave', e => { if (!e.relatedTarget) document.body.classList.remove('drop'); });
  addEventListener('drop', guard(async e => {
    e.preventDefault(); document.body.classList.remove('drop'); const f = e.dataTransfer.files[0]; if (!f || !await mayLeave()) return;
    say('Opening ' + f.name + '...'); const j = await (await fetch('/api/upload', { method: 'POST', headers: { 'X-Token': token, 'X-Name': encodeURIComponent(f.name) }, body: f })).json(); if (j.error) throw new Error(j.error); setState(j); await loaded();
  }));
}
async function alive() { // tells the server that this window is open
  try { const r = await fetch('/api/alive', { method: 'POST', headers: { 'X-Token': token } }), d = r.body.getReader(); while (!(await d.read()).done); } catch (e) { }
  setTimeout(async () => { try { await api('state'); alive(); } catch (e) { say(e.message, 'bad'); setTimeout(alive, 5000); } }, 500);
}
require.config({ paths: { vs: 'vs' } });
require(['vs/editor/editor.main'], guard(async () => {
  setup(); side('explorer'); showPanel('problems'); setView(view); alive();
  setState(await api('state')); if (st.name) { await loadTree(); pollIndex(); } activate(null); drawProblems();
}));
