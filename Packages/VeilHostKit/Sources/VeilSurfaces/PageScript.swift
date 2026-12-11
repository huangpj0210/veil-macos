/// Helpers the control layer installs in an isolated world of each document
/// (architecture §10.4 "不干扰被测页面"): the page's own scripts can neither see
/// nor change them, and they never add anything to the page's DOM.
enum PageScript {
    static let source = #"""
(() => {
  if (globalThis.__veil) return true;
  const mutation = { at: performance.now() };
  try {
    new MutationObserver(() => { mutation.at = performance.now(); })
      .observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
  } catch (e) {}
  const parentOf = (n) => n.parentElement || (n.parentNode && n.parentNode.host) || null;
  const normalize = (s) => (s || '').replace(/\s+/g, ' ').trim();
  function* roots(root) {
    yield root;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
    for (let n = walker.nextNode(); n; n = walker.nextNode()) {
      if (n.shadowRoot && n.shadowRoot.mode === 'open') yield* roots(n.shadowRoot);
    }
  }
  function queryAll(selector) {
    const out = [];
    for (const root of roots(document)) {
      try { out.push(...root.querySelectorAll(selector)); } catch (e) { throw new Error('invalid_selector'); }
    }
    return out;
  }
  const skipText = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'TITLE']);
  function byText(text, exact) {
    const needle = exact ? normalize(text) : normalize(text).toLowerCase();
    const matches = new Set();
    const visit = (el) => {
      if (skipText.has(el.tagName)) return false;
      let childMatched = false;
      const kids = [...el.children];
      if (el.shadowRoot && el.shadowRoot.mode === 'open') kids.push(...el.shadowRoot.children);
      for (const kid of kids) if (visit(kid)) childMatched = true;
      const own = normalize(el.shadowRoot ? el.shadowRoot.textContent + ' ' + el.textContent : el.textContent);
      const hay = exact ? own : own.toLowerCase();
      const ok = exact ? hay === needle : hay.includes(needle);
      if (ok && !childMatched) matches.add(el);
      return ok;
    };
    if (document.body) visit(document.body);
    return [...matches];
  }
  function editable(el) {
    const isField = (e) => (e instanceof HTMLInputElement &&
      !['checkbox', 'radio', 'button', 'submit', 'reset', 'file', 'image', 'range', 'color', 'hidden'].includes(e.type)) ||
      e instanceof HTMLTextAreaElement;
    if (!el || el.nodeType !== 1) return null;
    if (isField(el)) return el;
    if (el.isContentEditable) { let host = el; while (parentOf(host) && parentOf(host).isContentEditable) host = parentOf(host); return host; }
    if (el instanceof HTMLLabelElement && el.control && isField(el.control)) return el.control;
    const inner = [...el.querySelectorAll('input, textarea, [contenteditable]')].filter((e) => isField(e) || e.isContentEditable);
    return inner.length === 1 ? inner[0] : null;
  }
  function describe(el) {
    if (!el) return { role: '', name: '' };
    const role = (el.getAttribute && el.getAttribute('role')) || (el.tagName || '').toLowerCase();
    const name = normalize((el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title'))) || el.innerText || '').slice(0, 60);
    return { role, name };
  }
  function element(node) { return node && node.nodeType === 3 ? node.parentElement : node; }
  function state(node) {
    const el = element(node);
    if (!el || !el.isConnected) return { state: 'detached' };
    const rect = el.getBoundingClientRect();
    const style = getComputedStyle(el);
    let visible = rect.width > 0 && rect.height > 0 && style.visibility !== 'hidden' && style.visibility !== 'collapse';
    if (visible && el.checkVisibility) visible = el.checkVisibility({ visibilityProperty: true });
    let disabled = false;
    try { disabled = el.matches(':disabled'); } catch (e) {}
    for (let e = el; !disabled && e; e = parentOf(e)) if (e.getAttribute && e.getAttribute('aria-disabled') === 'true') disabled = true;
    const target = editable(el);
    const readonly = !!target && ((target.readOnly === true) || target.getAttribute('aria-readonly') === 'true');
    return { state: 'ok', visible, disabled, editable: !!target, readonly,
      rect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
      viewport: { width: innerWidth, height: innerHeight } };
  }
  function fromPoint(x, y) {
    let el = document.elementFromPoint(x, y);
    while (el && el.shadowRoot) { const inner = el.shadowRoot.elementFromPoint(x, y); if (!inner || inner === el) break; el = inner; }
    return el;
  }
  function hit(node, x, y) {
    const el = element(node);
    const target = fromPoint(x, y);
    if (!target) return { ok: false, by: null };
    for (let n = target; n; n = n.parentNode || n.host) if (n === el) return { ok: true };
    // A label forwards clicks to its control.
    if (target instanceof HTMLLabelElement && target.control === el) return { ok: true };
    return { ok: false, by: describe(target) };
  }
  function scrollPoint(node) {
    const el = element(node);
    let r = { left: 0, top: 0, right: innerWidth, bottom: innerHeight };
    for (let e = parentOf(el); e && e !== document.documentElement && e !== document.body; e = parentOf(e)) {
      const s = getComputedStyle(e);
      if (/(auto|scroll|overlay)/.test(s.overflowY + ' ' + s.overflowX) && (e.scrollHeight > e.clientHeight || e.scrollWidth > e.clientWidth)) {
        const b = e.getBoundingClientRect();
        r = { left: Math.max(r.left, b.left), top: Math.max(r.top, b.top), right: Math.min(r.right, b.right), bottom: Math.min(r.bottom, b.bottom) };
        break;
      }
    }
    return { x: (r.left + r.right) / 2, y: (r.top + r.bottom) / 2 };
  }
  function prepareFill(node) {
    const target = editable(element(node));
    if (!target) return null;
    target.focus();
    if (target.select) target.select();
    else { const range = document.createRange(); range.selectNodeContents(target); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(range); }
    return true;
  }
  function valueOf(node) {
    const el = editable(element(node)) || element(node);
    if (!el) return null;
    if ('value' in el && (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement)) return el.value;
    return (el.innerText || '').replace(/\n$/, '');
  }
  function selectOptions(node, wanted) {
    const el = element(node);
    if (!(el instanceof HTMLSelectElement)) return { error: 'not_select' };
    const options = [...el.options];
    const picked = [];
    for (const w of wanted) {
      const o = options.find((o) => o.value === w) || options.find((o) => normalize(o.label) === normalize(w)) ||
        options.find((o) => normalize(o.label).toLowerCase() === normalize(w).toLowerCase());
      if (!o) return { error: 'no_option', option: w, available: options.slice(0, 20).map((o) => o.label) };
      if (o.disabled) return { error: 'option_disabled', option: w };
      picked.push(o);
    }
    if (!el.multiple && picked.length > 1) return { error: 'not_multiple' };
    el.focus();
    for (const o of options) o.selected = picked.includes(o);
    el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return { selected: picked.map((o) => o.value) };
  }
  async function settledRect(node) {
    const el = element(node);
    const frame = () => new Promise((r) => requestAnimationFrame(() => r()));
    const a = el.getBoundingClientRect();
    await frame(); await frame();
    const b = el.getBoundingClientRect();
    return { moved: Math.abs(a.x - b.x) > 0.25 || Math.abs(a.y - b.y) > 0.25 || Math.abs(a.width - b.width) > 0.25 || Math.abs(a.height - b.height) > 0.25,
      rect: { x: b.x, y: b.y, width: b.width, height: b.height } };
  }
  function quiet() { return { mutationIdleMs: performance.now() - mutation.at, readyState: document.readyState, hidden: document.hidden }; }
  globalThis.__veil = { queryAll, byText, state, hit, scrollPoint, prepareFill, valueOf, selectOptions, settledRect, quiet, editable };
  return true;
})()
"""#
}
