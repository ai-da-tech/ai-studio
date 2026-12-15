import Foundation

/// The JavaScript the browser runs in a page for an agent: an outline of what is on it with a number on everything
/// that can be clicked or typed into, the actions on those numbers, and the console kept from the page's start.
enum PageScripts {
    /// Installed before the page's own scripts: console messages, uncaught errors and rejected promises, the last
    /// 300 kept in `window.__studioLog`.
    static let consoleRecorder = """
    (() => {
      if (window.__studioLog) return;
      const log = window.__studioLog = [];
      const keep = (level, parts) => {
        const text = parts.map(p => {
          if (p instanceof Error) return p.stack || String(p);
          if (typeof p === 'object') { try { return JSON.stringify(p); } catch (e) { return String(p); } }
          return String(p);
        }).join(' ');
        log.push(level + ': ' + text.slice(0, 2000));
        if (log.length > 300) log.shift();
      };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level];
        console[level] = function (...parts) { keep(level, parts); return original.apply(this, parts); };
      }
      window.addEventListener('error', e => keep('error', [e.message + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : '')]));
      window.addEventListener('unhandledrejection', e => keep('error', ['Unhandled rejection: ' + (e.reason && (e.reason.stack || e.reason.message) || e.reason)]));
    })();
    """

    /// The page as lines: headings, text, pictures by their alt text, and every control as
    /// `[n] role "name"` with its value or state; `n` is what the actions take. Hidden parts are left out.
    static func snapshot(limit: Int) -> String {
        """
        (() => {
          const limit = \(limit);
          document.querySelectorAll('[data-studio-ref]').forEach(e => e.removeAttribute('data-studio-ref'));
          const lines = [];
          let size = 0, next = 1, cut = false;
          const add = (depth, text) => {
            if (cut) return;
            const line = '  '.repeat(Math.min(depth, 12)) + text;
            size += line.length + 1;
            if (size > limit) { cut = true; return; }
            lines.push(line);
          };
          const clean = t => (t || '').replace(/\\s+/g, ' ').trim();
          const visible = e => {
            const s = getComputedStyle(e);
            if (s.display === 'none' || s.visibility === 'hidden' || Number(s.opacity) === 0) return false;
            const r = e.getBoundingClientRect();
            // Flutter's semantics host has no size of its own: its nodes are placed absolutely inside it.
            return r.width > 0 || r.height > 0 || s.display === 'contents' || e.children.length > 0;
          };
          const controls = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[contenteditable=""],[contenteditable=true],[onclick]';
          const roleOf = e => {
            const role = e.getAttribute('role');
            if (role) return role;
            switch (e.tagName) {
              case 'A': return 'link';
              case 'BUTTON': case 'SUMMARY': return 'button';
              case 'SELECT': return 'select';
              case 'TEXTAREA': return 'textbox';
              case 'INPUT': {
                const t = (e.type || 'text').toLowerCase();
                if (['checkbox', 'radio'].includes(t)) return t;
                if (['submit', 'button', 'reset', 'image'].includes(t)) return 'button';
                return t === 'text' ? 'textbox' : 'textbox:' + t;
              }
            }
            return e.isContentEditable ? 'textbox' : 'clickable';
          };
          const nameOf = e => {
            const label = e.labels && e.labels[0] ? e.labels[0].innerText : '';
            return clean(e.getAttribute('aria-label') || label || e.getAttribute('alt') || e.getAttribute('title')
              || (e.tagName === 'INPUT' ? (e.type === 'submit' || e.type === 'button' ? e.value : e.placeholder) : '')
              || (e.tagName === 'SELECT' ? '' : e.innerText) || e.getAttribute('placeholder') || '').slice(0, 100);
          };
          const control = (e, depth) => {
            const ref = next++;
            e.setAttribute('data-studio-ref', String(ref));
            let line = '[' + ref + '] ' + roleOf(e) + ' "' + nameOf(e) + '"';
            if (e.tagName === 'A') line += ' -> ' + (e.getAttribute('href') || '').slice(0, 120);
            if (e.tagName === 'INPUT' && ['checkbox', 'radio'].includes(e.type)) line += e.checked ? ' checked' : ' unchecked';
            else if (e.tagName === 'SELECT') line += ' = "' + clean(e.selectedOptions[0] ? e.selectedOptions[0].text : '') + '" of ' + Array.from(e.options).slice(0, 20).map(o => '"' + clean(o.text) + '"').join(', ');
            else if ('value' in e && e.tagName !== 'BUTTON' && e.value) line += ' = "' + String(e.value).slice(0, 200) + '"';
            if (e.disabled || e.getAttribute('aria-disabled') === 'true') line += ' disabled';
            if (e.getAttribute('aria-expanded')) line += ' expanded=' + e.getAttribute('aria-expanded');
            add(depth, line);
          };
          const walk = (e, depth) => {
            if (cut || !(e instanceof Element)) return;
            if (['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG', 'svg', 'HEAD'].includes(e.tagName)) return;
            if (!visible(e)) return;
            if (e.matches(controls)) { control(e, depth); return; }
            if (/^H[1-6]$/.test(e.tagName)) { add(depth, '#'.repeat(Number(e.tagName[1])) + ' ' + clean(e.innerText).slice(0, 200)); return; }
            if (e.tagName === 'IMG') { const alt = clean(e.getAttribute('alt')); if (alt) add(depth, 'img "' + alt.slice(0, 100) + '"'); return; }
            if (e.tagName === 'IFRAME') { add(depth, 'frame ' + (e.getAttribute('src') || '').slice(0, 120)); return; }
            const own = clean(Array.from(e.childNodes).filter(n => n.nodeType === 3).map(n => n.textContent).join(' '));
            if (own) add(depth, own.slice(0, 300));
            const children = e.shadowRoot ? Array.from(e.shadowRoot.children).concat(Array.from(e.children)) : Array.from(e.children);
            const deeper = own || e.getAttribute('role') || ['UL', 'OL', 'TABLE', 'FORM', 'NAV', 'MAIN', 'DIALOG', 'SECTION'].includes(e.tagName) ? depth + 1 : depth;
            for (const child of children) walk(child, deeper);
          };
          walk(document.body, 0);
          if (cut) lines.push('… the rest of the page is cut; scroll or look for text with browser_find');
          return lines.join('\\n');
        })()
        """
    }

    /// The control numbered `ref`, scrolled into view, or an error naming what went wrong.
    private static func element(_ ref: Int) -> String {
        """
        const e = document.querySelector('[data-studio-ref="\(ref)"]');
        if (!e) return 'error: no element [\(ref)] on the page now; take a new snapshot';
        e.scrollIntoView({block: 'center', inline: 'center'});
        """
    }

    static func click(_ ref: Int) -> String {
        """
        (() => {
          \(element(ref))
          if (e.disabled) return 'error: [\(ref)] is disabled';
          const r = e.getBoundingClientRect();
          const at = {bubbles: true, cancelable: true, view: window, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2};
          for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup']) e.dispatchEvent(new (type.startsWith('pointer') ? PointerEvent : MouseEvent)(type, at));
          e.click();
          return 'clicked';
        })()
        """
    }

    /// Types `text` into a field as a person's typing would end: the value set the way frameworks watch for it,
    /// `input` and `change` sent; `submit` then submits its form or presses Enter.
    static func type(_ ref: Int, text: String, submit: Bool) -> String {
        """
        (() => {
          \(element(ref))
          const text = \(jsString(text));
          e.focus();
          if (e.isContentEditable) {
            e.textContent = text;
            e.dispatchEvent(new InputEvent('input', {bubbles: true, data: text}));
          } else if ('value' in e) {
            const proto = Object.getPrototypeOf(e);
            const setter = Object.getOwnPropertyDescriptor(proto, 'value');
            if (setter && setter.set) setter.set.call(e, text); else e.value = text;
            e.dispatchEvent(new Event('input', {bubbles: true}));
            e.dispatchEvent(new Event('change', {bubbles: true}));
          } else {
            return 'error: [\(ref)] takes no text';
          }
          if (\(submit)) {
            const key = {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true};
            const go = e.dispatchEvent(new KeyboardEvent('keydown', key));
            e.dispatchEvent(new KeyboardEvent('keyup', key));
            if (go && e.form) { e.form.requestSubmit ? e.form.requestSubmit() : e.form.submit(); }
          }
          return 'typed';
        })()
        """
    }

    /// Picks the option whose text or value is `option`.
    static func select(_ ref: Int, option: String) -> String {
        """
        (() => {
          \(element(ref))
          if (e.tagName !== 'SELECT') return 'error: [\(ref)] is not a list to choose from';
          const wanted = \(jsString(option)).trim().toLowerCase();
          const found = Array.from(e.options).find(o => o.text.trim().toLowerCase() === wanted || o.value.toLowerCase() === wanted)
            || Array.from(e.options).find(o => o.text.toLowerCase().includes(wanted));
          if (!found) return 'error: no option "' + wanted + '"; there are ' + Array.from(e.options).map(o => '"' + o.text.trim() + '"').join(', ');
          e.value = found.value;
          e.dispatchEvent(new Event('input', {bubbles: true}));
          e.dispatchEvent(new Event('change', {bubbles: true}));
          return 'chose "' + found.text.trim() + '"';
        })()
        """
    }

    /// Scrolls the page by screens (negative goes up), or to the control `ref`.
    static func scroll(screens: Double, ref: Int?) -> String {
        if let ref {
            return "(() => { \(element(ref)) return 'scrolled to [\(ref)]'; })()"
        }
        return "(() => { window.scrollBy(0, window.innerHeight * \(screens)); return 'scrolled to ' + Math.round(window.scrollY) + ' of ' + Math.round(document.documentElement.scrollHeight - window.innerHeight); })()"
    }

    /// The page's text as lines: its own, and a Flutter app's semantics node by node — they are inline elements
    /// placed absolutely, which `innerText` runs together — with the labels of its fields.
    private static let pageLines = """
        const pageLines = () => {
          // A Flutter app's own text is all in its semantics; the rest of its page is Flutter's machinery.
          const flutter = document.querySelector('flt-semantics-host');
          const lines = flutter ? [] : (document.body ? document.body.innerText : '').split('\\n');
          if (flutter) {
            document.querySelectorAll('flt-semantics-host *').forEach(e => {
              const own = Array.from(e.childNodes).filter(n => n.nodeType === 3).map(n => n.textContent).join(' ');
              if (own.trim()) lines.push(own);
              const label = e.getAttribute('aria-label');
              if (label) lines.push(label);
            });
          }
          return lines.map(l => l.trim()).filter(Boolean);
        };
        """

    /// Whether the page's text has `text`, case ignored.
    static func has(_ text: String) -> String {
        """
        (() => {
          \(pageLines)
          const wanted = \(jsString(text)).toLowerCase();
          return pageLines().some(l => l.toLowerCase().includes(wanted));
        })()
        """
    }

    /// The page's lines with `text`, a few around each.
    static func find(_ text: String) -> String {
        """
        (() => {
          \(pageLines)
          const wanted = \(jsString(text)).toLowerCase();
          const lines = pageLines();
          const hits = [];
          lines.forEach((l, i) => { if (l.toLowerCase().includes(wanted)) hits.push(lines.slice(Math.max(0, i - 1), i + 2).join(' | ')); });
          return hits.length ? hits.slice(0, 30).join('\\n') : 'not on the page';
        })()
        """
    }

    /// Turns on a Flutter app's semantics by its own "Enable accessibility" placeholder; true when it was off.
    static let flutterSemantics = """
        (() => {
          const placeholder = document.querySelector('flt-semantics-placeholder');
          if (!placeholder || !placeholder.isConnected) return false;
          placeholder.click();
          return true;
        })()
        """

    /// Focuses the field numbered `ref` when it is a Flutter app's; true when it is.
    static func focusFlutterField(_ ref: Int) -> String {
        """
        (() => {
          const e = document.querySelector('[data-studio-ref="\(ref)"]');
          if (!e || !e.closest('flt-semantics-host')) return false;
          e.focus();
          e.click();
          return true;
        })()
        """
    }

    /// The console kept since the last call, emptied.
    static let takeConsole = "(() => { const log = window.__studioLog || []; const out = log.join('\\n'); log.length = 0; return out; })()"

    /// Text as a JavaScript string literal.
    static func jsString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }
}
