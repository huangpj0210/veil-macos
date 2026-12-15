/// Extended isolated-world helpers for Veil's browser control layer:
/// label/placeholder locators, filtering, text selection, safe property reading,
/// virtual clipboard paste, coordinate inspection, readable extraction, and page asset inventory.
extension PageScript {
    static let fullSource = PageScript.source + ";\n" + extrasSource

    static let extrasSource = #"""
(() => {
  const v = globalThis.__veil;
  if (!v || v.__extras) return true;
  v.__extras = true;

  const normalize = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const element = (node) => node && node.nodeType === 3 ? node.parentElement : node;
  const parentOf = (n) => n.parentElement || (n.parentNode && n.parentNode.host) || null;

  function* allElements(root = document) {
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
    for (let n = walker.nextNode(); n; n = walker.nextNode()) {
      yield n;
      if (n.shadowRoot && n.shadowRoot.mode === 'open') yield* allElements(n.shadowRoot);
    }
  }

  function matchText(haystack, needle, exact) {
    const a = normalize(haystack);
    const b = normalize(needle);
    return exact ? a === b : a.toLowerCase().includes(b.toLowerCase());
  }

  function ariaLabelledByText(el) {
    const ids = (el.getAttribute('aria-labelledby') || '').trim().split(/\s+/).filter(Boolean);
    if (!ids.length) return '';
    const root = el.getRootNode();
    const parts = [];
    for (const id of ids) {
      const target = (root && root.getElementById ? root.getElementById(id) : null) || document.getElementById(id);
      if (target) parts.push(target.textContent || '');
    }
    return parts.join(' ');
  }

  function labelTextFor(el) {
    const aria = el.getAttribute('aria-label');
    if (aria) return aria;
    const labelled = ariaLabelledByText(el);
    if (labelled) return labelled;
    if (el.labels && el.labels.length) {
      return [...el.labels].map((l) => l.textContent || '').join(' ');
    }
    let p = parentOf(el);
    while (p) {
      if (p.tagName === 'LABEL') return p.textContent || '';
      p = parentOf(p);
    }
    return '';
  }

  function byLabel(text, exact) {
    const out = [];
    const seen = new Set();
    for (const el of allElements(document)) {
      const role = el.getAttribute('role') || '';
      const isControl = ['INPUT', 'TEXTAREA', 'SELECT', 'BUTTON', 'METER', 'OUTPUT', 'PROGRESS'].includes(el.tagName)
        || el.isContentEditable || role !== '';
      if (!isControl) continue;
      const lbl = labelTextFor(el);
      if (lbl && matchText(lbl, text, exact) && !seen.has(el)) {
        seen.add(el);
        out.push(el);
      }
    }
    return out;
  }

  function byPlaceholder(text, exact) {
    const out = [];
    for (const el of allElements(document)) {
      const ph = el.getAttribute('placeholder');
      if (ph && matchText(ph, text, exact)) out.push(el);
    }
    return out;
  }

  function nodeMatchesFilter(node, hasText, exact, visibleOnly) {
    const el = element(node);
    if (!el || !el.isConnected) return false;
    if (visibleOnly) {
      const st = v.state(el);
      if (st.state !== 'ok' || !st.visible) return false;
    }
    if (hasText !== null && hasText !== undefined) {
      const content = normalize((el.innerText || el.textContent || ''));
      if (!matchText(content, hasText, !!exact)) return false;
    }
    return true;
  }

  function checkedState(node) {
    const el = element(node);
    if (!el || !el.isConnected) return { error: 'detached' };
    if (el instanceof HTMLInputElement && (el.type === 'checkbox' || el.type === 'radio')) {
      return { checkable: true, checked: !!el.checked, mixed: !!el.indeterminate };
    }
    const aria = el.getAttribute('aria-checked');
    if (aria === 'true' || aria === 'false' || aria === 'mixed') {
      return { checkable: true, checked: aria === 'true', mixed: aria === 'mixed' };
    }
    const role = (el.getAttribute('role') || '').toLowerCase();
    if (role === 'checkbox' || role === 'switch' || role === 'radio' || role === 'menuitemcheckbox' || role === 'menuitemradio') {
      return { checkable: true, checked: false, mixed: false };
    }
    return { checkable: false, checked: false, mixed: false };
  }

  function selectText(node, text, prefix, suffix, mode) {
    const target = v.editable(element(node)) || element(node);
    if (!target || !target.isConnected) return { error: 'detached' };
    target.focus();
    const fullQuery = `${prefix || ''}${text}${suffix || ''}`;
    if (!fullQuery) return { error: 'empty_query' };

    if (target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) {
      const val = target.value || '';
      const idx = val.indexOf(fullQuery);
      if (idx < 0) return { error: 'text_not_found' };
      const start = idx + (prefix ? prefix.length : 0);
      const end = start + text.length;
      if (mode === 'before') target.setSelectionRange(start, start);
      else if (mode === 'after') target.setSelectionRange(end, end);
      else target.setSelectionRange(start, end);
      return { ok: true, start, end };
    }

    if (target.isContentEditable) {
      const walker = document.createTreeWalker(target, NodeFilter.SHOW_TEXT);
      const chunks = [];
      let combined = '';
      for (let t = walker.nextNode(); t; t = walker.nextNode()) {
        const s = t.nodeValue || '';
        chunks.push({ node: t, start: combined.length, end: combined.length + s.length });
        combined += s;
      }
      const idx = combined.indexOf(fullQuery);
      if (idx < 0) return { error: 'text_not_found' };
      const start = idx + (prefix ? prefix.length : 0);
      const end = start + text.length;
      const locate = (offset) => {
        for (const c of chunks) {
          if (offset <= c.end) return { node: c.node, offset: Math.max(0, offset - c.start) };
        }
        const last = chunks[chunks.length - 1];
        return last ? { node: last.node, offset: last.node.length } : null;
      };
      const a = locate(mode === 'after' ? end : start);
      const b = locate(mode === 'before' ? start : end);
      if (!a || !b) return { error: 'text_not_found' };
      const range = document.createRange();
      range.setStart(a.node, a.offset);
      range.setEnd(b.node, b.offset);
      const sel = getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      return { ok: true, start, end };
    }
    return { error: 'not_editable' };
  }

  function readNode(node, attrName) {
    const el = element(node);
    if (!el || !el.isConnected) return { error: 'detached' };
    const st = v.state(el);
    const chk = checkedState(el);
    const rect = st.rect || { x: 0, y: 0, width: 0, height: 0 };
    const tagName = (el.tagName || '').toLowerCase();
    const sensitiveTokens = new Set(['one-time-code', 'cc-number', 'cc-csc', 'cc-exp', 'cc-exp-month', 'cc-exp-year', 'current-password', 'new-password']);
    const autocompleteTokens = (el.getAttribute('autocomplete') || '').toLowerCase().trim().split(/\s+/).filter(Boolean);
    const isPasswordInput = tagName === 'input' && (el.getAttribute('type') || '').toLowerCase() === 'password';
    const isSensitive = isPasswordInput || autocompleteTokens.some((tok) => sensitiveTokens.has(tok));
    const role = el.getAttribute('role') || tagName;
    const name = normalize(labelTextFor(el) || el.getAttribute('title') || el.innerText || '').slice(0, 200);
    const rawVal = v.valueOf(el);
    const val = isSensitive ? '•••' : (rawVal != null ? String(rawVal) : null);
    let attrVal = attrName ? el.getAttribute(attrName) : null;
    if (isSensitive && attrName && attrName.toLowerCase() === 'value' && attrVal != null) {
      attrVal = '•••';
    }
    return {
      tagName,
      role,
      name,
      innerText: el.innerText != null ? String(el.innerText) : '',
      textContent: el.textContent != null ? String(el.textContent) : '',
      value: val,
      attr: attrVal,
      visible: !!st.visible,
      enabled: !st.disabled,
      checked: chk.checkable ? (chk.mixed ? 'mixed' : chk.checked) : null,
      box: rect
    };
  }

  function pasteInto(node, plainText, htmlText) {
    const target = node ? (v.editable(element(node)) || element(node)) : document.activeElement;
    if (!target || !target.isConnected) return { error: 'no_target' };
    target.focus();
    let handled = false;
    try {
      const dt = new DataTransfer();
      if (plainText != null) dt.setData('text/plain', plainText);
      if (htmlText != null) dt.setData('text/html', htmlText);
      const evt = new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: dt });
      handled = !target.dispatchEvent(evt);
    } catch (e) {}
    if (handled) return { ok: true, intercepted: true };

    if (target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) {
      const start = target.selectionStart ?? target.value.length;
      const end = target.selectionEnd ?? target.value.length;
      const insert = plainText ?? '';
      target.value = target.value.slice(0, start) + insert + target.value.slice(end);
      const caret = start + insert.length;
      target.setSelectionRange(caret, caret);
      target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
      target.dispatchEvent(new Event('change', { bubbles: true }));
      return { ok: true };
    }
    if (target.isContentEditable) {
      if (htmlText && document.queryCommandSupported && document.queryCommandSupported('insertHTML')) {
        document.execCommand('insertHTML', false, htmlText);
      } else if (document.queryCommandSupported && document.queryCommandSupported('insertText')) {
        document.execCommand('insertText', false, plainText ?? '');
      } else {
        target.textContent = (target.textContent || '') + (plainText ?? '');
      }
      target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
      return { ok: true };
    }
    return { ok: true };
  }

  function cssEscape(id) {
    return (typeof CSS !== 'undefined' && CSS.escape) ? CSS.escape(id) : id.replace(/[^a-zA-Z0-9_-]/g, '\\$&');
  }

  function buildCssPath(el) {
    if (el.id) return `#${cssEscape(el.id)}`;
    const parts = [];
    let cur = el;
    for (let depth = 0; cur && cur.nodeType === 1 && depth < 4; depth++) {
      if (cur.id) { parts.unshift(`#${cssEscape(cur.id)}`); break; }
      let seg = cur.tagName.toLowerCase();
      const parent = cur.parentElement;
      if (parent) {
        const siblings = [...parent.children].filter((c) => c.tagName === cur.tagName);
        if (siblings.length > 1) seg += `:nth-of-type(${siblings.indexOf(cur) + 1})`;
      }
      parts.unshift(seg);
      cur = parent;
    }
    return parts.join(' > ');
  }

  function isInteractableEl(el) {
    if (!el || el.nodeType !== 1) return false;
    const tag = el.tagName;
    if (['A', 'BUTTON', 'INPUT', 'SELECT', 'TEXTAREA', 'SUMMARY'].includes(tag)) return true;
    const role = (el.getAttribute('role') || '').toLowerCase();
    if (['button', 'link', 'textbox', 'searchbox', 'combobox', 'checkbox', 'radio', 'switch', 'tab', 'menuitem'].includes(role)) return true;
    if (el.isContentEditable || (el.hasAttribute('tabindex') && el.getAttribute('tabindex') !== '-1')) return true;
    return false;
  }

  function mediaSourceUrl(el) {
    if (!el || el.nodeType !== 1) return '';
    if (el.tagName === 'IMG' && (el.currentSrc || el.src)) return el.currentSrc || el.src;
    if ((el.tagName === 'VIDEO' || el.tagName === 'AUDIO') && (el.currentSrc || el.src)) return el.currentSrc || el.src;
    if (el.tagName === 'SOURCE' && el.src) return el.src;
    if (el.tagName === 'A' && el.href) return el.href;
    const bg = getComputedStyle(el).backgroundImage || '';
    const m = /url\(["']?([^"')]+)["']?\)/.exec(bg);
    return m ? m[1] : '';
  }

  // Read build metadata only for an explicit pick in the Mac viewer.
  function developmentLocation(element) {
    if (!/^https?:$/.test(location.protocol) ||
        !/^(?:([a-z0-9-]+\.)*localhost|127\.\d+\.\d+\.\d+|\[::1\]|0\.0\.0\.0)$/i.test(location.hostname)) return null;
    for (let n = element, depth = 0; n && depth < 32; n = parentOf(n), depth++) {
      const file = n.getAttribute('data-astro-source-file');
      const line = n.getAttribute('data-astro-source-loc');
      const vue = n.getAttribute('data-v-inspector');
      const insp = n.getAttribute('data-insp-path');
      if (file && file.length <= 1024 && (!line || line.length <= 24)) return line ? file + ':' + line : file;
      if (vue && vue.length <= 1024) return vue;
      if (insp && insp.length <= 1024) return insp.replace(/(:\d+:\d+):[a-z][\w.-]*$/i, '$1');
    }
    return null;
  }

  function inspectPoint(x, y, includeNonInteractable, includeSource = false) {
    let stack = document.elementsFromPoint(x, y) || [];
    if (stack.length) {
      let top = stack[0];
      while (top && top.shadowRoot && top.shadowRoot.elementsFromPoint) {
        const inner = top.shadowRoot.elementsFromPoint(x, y) || [];
        if (!inner.length || inner[0] === top) break;
        stack = [...inner, ...stack];
        top = inner[0];
      }
    }
    const items = [];
    const seen = new Set();
    for (const el of stack) {
      if (seen.has(el)) continue;
      seen.add(el);
      const interactable = isInteractableEl(el);
      if (!includeNonInteractable && !interactable && el.tagName !== 'IFRAME' && el.tagName !== 'IMG') continue;
      const rect = el.getBoundingClientRect();
      const role = el.getAttribute('role') || el.tagName.toLowerCase();
      const ariaName = normalize(labelTextFor(el) || el.getAttribute('alt') || el.getAttribute('title') || el.innerText || '').slice(0, 120);
      const testId = el.getAttribute('data-testid');
      const placeholder = el.getAttribute('placeholder');
      const candidates = [];
      if (testId) candidates.push(`testid=${testId}`);
      if (ariaName && role && ['button', 'link', 'textbox', 'checkbox', 'radio', 'combobox', 'tab', 'heading', 'a', 'input'].includes(role)) {
        const mapped = role === 'a' ? 'link' : role;
        candidates.push(`role=${mapped}[name="${ariaName.replace(/"/g, '\\"')}"]`);
      }
      if (placeholder) candidates.push(`placeholder="${placeholder.replace(/"/g, '\\"')}"`);
      const css = buildCssPath(el);
      if (css) candidates.push(`css=${css}`);
      const item = {
        tagName: el.tagName.toLowerCase(),
        role,
        ariaName: ariaName || null,
        testId: testId || null,
        visibleText: normalize(el.innerText || '').slice(0, 160) || null,
        imageUrl: mediaSourceUrl(el) || null,
        boundingBox: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
        interactable,
        candidates
      };
      if (includeSource && !items.length) item.sourceMarker = developmentLocation(el);
      if (el.tagName === 'IFRAME') {
        item.isIframe = true;
        item.iframeSrc = el.src || '';
        item.iframeName = el.name || el.getAttribute('title') || '';
      }
      items.push(item);
      if (items.length >= 6) break;
    }
    if (!items.length && stack.length) {
      const el = stack[0];
      const rect = el.getBoundingClientRect();
      const css = buildCssPath(el);
      items.push({
        tagName: el.tagName.toLowerCase(),
        role: el.getAttribute('role') || el.tagName.toLowerCase(),
        ariaName: null,
        testId: el.getAttribute('data-testid') || null,
        visibleText: normalize(el.innerText || '').slice(0, 160) || null,
        imageUrl: mediaSourceUrl(el) || null,
        boundingBox: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
        interactable: false,
        candidates: css ? [`css=${css}`] : []
      });
    }
    return items;
  }

  function extractReadableContent(maxChars, format) {
    const limit = Math.max(500, Math.min(maxChars || 20000, 80000));
    const root = document.querySelector('main, article, [role="main"]') || document.body || document.documentElement;
    if (!root) return { title: document.title || '', url: location.href, text: '', truncated: false };
    const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG', 'NAV', 'FOOTER']);
    const blocks = [];
    let length = 0;
    let truncated = false;

    function pushLine(line) {
      const cleaned = line.replace(/[ \t]+/g, ' ').trim();
      if (!cleaned) return;
      if (length + cleaned.length + 2 > limit) {
        const remain = Math.max(0, limit - length);
        if (remain > 20) blocks.push(cleaned.slice(0, remain));
        truncated = true;
        return;
      }
      blocks.push(cleaned);
      length += cleaned.length + 2;
    }

    function inlineText(el) {
      let s = '';
      for (const child of el.childNodes) {
        if (child.nodeType === 3) { s += child.nodeValue || ''; continue; }
        if (child.nodeType !== 1) continue;
        if (skip.has(child.tagName)) continue;
        if (format === 'markdown' && child.tagName === 'A' && child.href) {
          const t = normalize(child.textContent || '');
          if (t) { s += `[${t}](${child.href})`; continue; }
        }
        if (format === 'markdown' && child.tagName === 'CODE') {
          s += '`' + (child.textContent || '') + '`';
          continue;
        }
        s += inlineText(child);
      }
      return s;
    }

    function walk(el) {
      if (truncated || !el || el.nodeType !== 1 || skip.has(el.tagName)) return;
      const st = getComputedStyle(el);
      if (st.display === 'none' || st.visibility === 'hidden') return;
      const tag = el.tagName;
      if (/^H[1-6]$/.test(tag)) {
        const level = Number(tag[1]);
        const prefix = format === 'markdown' ? '#'.repeat(level) + ' ' : '';
        pushLine(prefix + inlineText(el));
        return;
      }
      if (tag === 'PRE') {
        const code = (el.textContent || '').trim();
        if (code) pushLine(format === 'markdown' ? '```\n' + code + '\n```' : code);
        return;
      }
      if (tag === 'LI') {
        pushLine((format === 'markdown' ? '- ' : '• ') + inlineText(el));
        return;
      }
      if (tag === 'P' || tag === 'BLOCKQUOTE') {
        pushLine((tag === 'BLOCKQUOTE' && format === 'markdown' ? '> ' : '') + inlineText(el));
        return;
      }
      const hasBlockChildren = [...el.children].some((c) => ['P','DIV','SECTION','ARTICLE','MAIN','UL','OL','LI','PRE','TABLE','H1','H2','H3','H4','H5','H6','BLOCKQUOTE'].includes(c.tagName));
      if (!hasBlockChildren) {
        const t = inlineText(el);
        if (normalize(t)) pushLine(t);
        return;
      }
      for (const child of el.children) {
        if (truncated) break;
        walk(child);
      }
    }
    walk(root);
    return { title: document.title || '', url: location.href, text: blocks.join('\n\n'), truncated };
  }

  function collectPageAssets() {
    const assetsByUrl = new Map();
    const inlineSvgs = [];
    function add(url, kind, name, sourceKind) {
      if (!url || url.startsWith('javascript:')) return;
      let abs = url;
      try { abs = new URL(url, location.href).href; } catch (e) {}
      if (!assetsByUrl.has(abs)) {
        assetsByUrl.set(abs, { url: abs, kind, name: name || abs.split('/').pop()?.split('?')[0] || kind, sources: [sourceKind] });
      } else {
        const entry = assetsByUrl.get(abs);
        if (!entry.sources.includes(sourceKind)) entry.sources.push(sourceKind);
      }
    }
    for (const el of allElements(document)) {
      const tag = el.tagName;
      if (tag === 'IMG') add(el.currentSrc || el.getAttribute('src'), 'image', el.getAttribute('alt') || '', 'attribute');
      else if (tag === 'VIDEO' || tag === 'AUDIO') add(el.currentSrc || el.getAttribute('src'), 'video', '', 'attribute');
      else if (tag === 'SOURCE') add(el.getAttribute('src'), 'video', '', 'attribute');
      else if (tag === 'SCRIPT' && el.src) add(el.src, 'script', '', 'attribute');
      else if (tag === 'LINK') {
        const rel = (el.getAttribute('rel') || '').toLowerCase();
        if (rel.includes('stylesheet') && el.href) add(el.href, 'stylesheet', '', 'attribute');
        else if (rel.includes('icon') && el.href) add(el.href, 'image', 'favicon', 'attribute');
      } else if (tag === 'A' && el.href && /\.pdf(\?|#|$)/i.test(el.href)) {
        add(el.href, 'pdf', normalize(el.textContent || ''), 'attribute');
      } else if (tag === 'SVG' && inlineSvgs.length < 40) {
        const markup = el.outerHTML || '';
        if (markup.length <= 65536) {
          inlineSvgs.push({ name: el.getAttribute('aria-label') || `svg-${inlineSvgs.length + 1}`, markup });
        }
      }
      const bg = getComputedStyle(el).backgroundImage || '';
      const matches = bg.matchAll(/url\(["']?([^"')]+)["']?\)/g);
      for (const m of matches) add(m[1], 'image', '', 'computedStyle');
      if (assetsByUrl.size >= 300) break;
    }
    try {
      for (const res of performance.getEntriesByType('resource')) {
        if (assetsByUrl.size >= 400) break;
        const init = res.initiatorType || '';
        const kind = init === 'img' ? 'image' : init === 'css' ? 'stylesheet' : init === 'script' ? 'script' : (/\.(woff2?|ttf|otf)(\?|$)/i.test(res.name) ? 'font' : 'other');
        if (kind !== 'other' || /\.pdf(\?|$)/i.test(res.name)) add(res.name, kind, '', 'resource');
      }
    } catch (e) {}
    return { pageUrl: location.href, assets: [...assetsByUrl.values()], inlineSvgs };
  }

  function mediaSource(node) {
    const el = element(node);
    return el ? mediaSourceUrl(el) : '';
  }

  const vpStore = new Map();
  let vpNextToken = 1;
  const vpSkipTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD']);
  const vpKeepAttrs = ['href', 'target', 'data-testid', 'type', 'autocomplete', 'placeholder', 'contenteditable', 'multiple'];
  const vpInteractiveTags = new Set(['A', 'BUTTON', 'INPUT', 'SELECT', 'TEXTAREA', 'IFRAME']);

  function vpFromPoint(x, y) {
    let el = document.elementFromPoint(x, y);
    while (el && el.shadowRoot) {
      const inner = el.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === el) break;
      el = inner;
    }
    return el;
  }

  function vpIsCovered(el, rect) {
    if (rect.width <= 0 || rect.height <= 0) return false;
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    if (cx < 0 || cy < 0 || cx >= innerWidth || cy >= innerHeight) return false;
    const top = vpFromPoint(cx, cy);
    if (!top) return false;
    for (let n = top; n; n = parentOf(n)) {
      if (n === el) return false;
    }
    if (top instanceof HTMLLabelElement && top.control === el) return false;
    const viewArea = innerWidth * innerHeight;
    for (let n = top; n && n !== document.documentElement; n = parentOf(n)) {
      let containsEl = false;
      for (let k = el; k; k = parentOf(k)) {
        if (k === n) { containsEl = true; break; }
      }
      if (containsEl) break;
      const pos = getComputedStyle(n).position;
      if (pos === 'absolute' || pos === 'fixed' || pos === 'sticky') {
        const nr = n.getBoundingClientRect();
        if (nr.width * nr.height < viewArea * 0.8) return true;
      }
    }
    return false;
  }

  function viewportScan(opts) {
    const o = opts || {};
    const root = document.documentElement;
    if (!root) return { fast: false };
    const threshold = typeof o.threshold === 'number' ? o.threshold : 400;
    if (threshold >= 0) {
      let count = 0;
      const countStack = [root];
      while (countStack.length && count <= threshold) {
        const cur = countStack.pop();
        count++;
        if (cur.shadowRoot && cur.shadowRoot.mode === 'open' && cur.shadowRoot.children) {
          const sk = cur.shadowRoot.children;
          for (let i = sk.length - 1; i >= 0; i--) countStack.push(sk[i]);
        }
        const kids = cur.children;
        if (kids) {
          for (let i = kids.length - 1; i >= 0; i--) countStack.push(kids[i]);
        }
      }
      if (count <= threshold) return { fast: false };
    }

    const clipLeft = typeof o.clipLeft === 'number' ? o.clipLeft : -1;
    const clipTop = typeof o.clipTop === 'number' ? o.clipTop : -1;
    const clipRight = typeof o.clipRight === 'number' ? o.clipRight : innerWidth + 1;
    const clipBottom = typeof o.clipBottom === 'number' ? o.clipBottom : innerHeight + 1;
    const baseX = typeof o.baseX === 'number' ? o.baseX : window.scrollX;
    const baseY = typeof o.baseY === 'number' ? o.baseY : window.scrollY;
    const includeText = !!o.includeText;
    const maxElements = Math.max(400, Math.min(2000, Math.ceil((o.maxChars || 12000) / 5)));

    const hitSet = new Set();
    const stack = [root];
    while (stack.length && hitSet.size < maxElements) {
      const el = stack.pop();
      if (!el || vpSkipTags.has(el.tagName)) continue;
      const r = el.getBoundingClientRect();
      if (r.width === 0 && r.height === 0) {
        if (getComputedStyle(el).display === 'none') continue;
      } else if (r.right >= clipLeft && r.left <= clipRight && r.bottom >= clipTop && r.top <= clipBottom) {
        const st = getComputedStyle(el);
        if (st.display === 'none') continue;
        if (st.visibility !== 'hidden' && st.visibility !== 'collapse') {
          hitSet.add(el);
        }
      }
      if (el.shadowRoot && el.shadowRoot.mode === 'open' && el.shadowRoot.children) {
        const sk = el.shadowRoot.children;
        for (let i = sk.length - 1; i >= 0; i--) stack.push(sk[i]);
      }
      const kids = el.children;
      if (kids) {
        for (let i = kids.length - 1; i >= 0; i--) stack.push(kids[i]);
      }
    }

    const allSet = new Set();
    for (const el of hitSet) {
      let cur = el;
      while (cur && !allSet.has(cur)) {
        allSet.add(cur);
        cur = parentOf(cur);
      }
    }
    const allEls = [...allSet];
    const items = [];
    const textNodes = [];
    const texts = [];
    const range = includeText ? document.createRange() : null;

    for (const el of allEls) {
      const r = el.getBoundingClientRect();
      const st = getComputedStyle(el);
      const visible = (r.width > 0 || r.height > 0) && st.visibility !== 'hidden' && st.visibility !== 'collapse' && st.display !== 'none';
      const attrs = {};
      for (const k of vpKeepAttrs) {
        if (el.hasAttribute(k)) attrs[k] = el.getAttribute(k) || '';
      }
      const clickable = vpInteractiveTags.has(el.tagName) || el.hasAttribute('onclick') ||
        el.getAttribute('tabindex') !== null || st.cursor === 'pointer';
      const checkCover = visible && hitSet.has(el) &&
        (vpInteractiveTags.has(el.tagName) || el.hasAttribute('role') || el.isContentEditable || el.getAttribute('tabindex') !== null);
      items.push({
        rect: { x: baseX + r.left, y: baseY + r.top, width: r.width, height: r.height },
        visible,
        pointerEvents: st.pointerEvents !== 'none',
        positioned: st.position === 'absolute' || st.position === 'fixed' || st.position === 'sticky',
        attrs,
        clickable,
        covered: checkCover ? vpIsCovered(el, r) : false,
      });
      if (includeText && visible && hitSet.has(el)) {
        for (let child = el.firstChild; child; child = child.nextSibling) {
          if (child.nodeType !== 3 || !child.nodeValue || !child.nodeValue.trim()) continue;
          range.selectNodeContents(child);
          const tr = range.getBoundingClientRect();
          if ((tr.width > 0 || tr.height > 0) && tr.right >= clipLeft && tr.left <= clipRight && tr.bottom >= clipTop && tr.top <= clipBottom) {
            textNodes.push(child);
            texts.push({
              rect: { x: baseX + tr.left, y: baseY + tr.top, width: tr.width, height: tr.height },
            });
          }
        }
      }
    }

    const token = vpNextToken++;
    vpStore.set(token, [...allEls, ...textNodes]);
    return { fast: true, token, elementCount: allEls.length, items, texts };
  }

  function takeViewportNodes(token) {
    return vpStore.get(token) || [];
  }

  function releaseViewportScan(token) {
    vpStore.delete(token);
  }

  Object.assign(v, { byLabel, byPlaceholder, nodeMatchesFilter, checkedState, selectText, readNode, pasteInto, inspectPoint, extractReadableContent, collectPageAssets, mediaSource, viewportScan, takeViewportNodes, releaseViewportScan });
  return true;
})()
"""#
}
