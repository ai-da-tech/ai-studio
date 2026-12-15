import WebKit

/// The element picker of the preview panel: a script in a content world of its own, which the page's scripts can
/// neither see nor call, and the one message handler it talks to the app through.
enum PickerScript {
    /// The picker's world; the page runs in `.page` and can't reach its handler.
    @MainActor static let world = WKContentWorld.world(name: "AIStudioPicker")
    static let handler = "picker"

    /// Installs `window.__aiStudioPicker` with `start()`, `stop()` and `selector(element)`. While on it outlines the element under the
    /// pointer; a click — a real one, not a page's made-up event — picks it and posts `{type: "pick", …}`, Esc
    /// posts `{type: "cancel"}`. The page's own handlers don't see the pointer meanwhile.
    static let source = #"""
    (() => {
      if (window.__aiStudioPicker) return;
      const post = (message) => { try { window.webkit.messageHandlers.picker.postMessage(message); } catch (e) {} };
      const esc = (s) => (window.CSS && CSS.escape) ? CSS.escape(s) : String(s).replace(/[^a-zA-Z0-9_-]/g, (c) => '\\' + c);
      const unique = (sel) => { try { return document.querySelectorAll(sel).length === 1; } catch (e) { return false; } };
      const quoted = (s) => '"' + String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';

      function selector(el) {
        if (el.id && unique('#' + esc(el.id))) return '#' + esc(el.id);
        const parts = [];
        let node = el;
        while (node && node.nodeType === 1 && node !== document.documentElement) {
          if (node !== el && node.id && unique('#' + esc(node.id))) { parts.unshift('#' + esc(node.id)); break; }
          let part = node.localName;
          const testID = node.getAttribute('data-testid') || node.getAttribute('data-test-id');
          if (testID) {
            part += '[data-testid=' + quoted(testID) + ']';
          } else {
            const classes = Array.from(node.classList).filter((c) => c.length < 40 && !/^(hover|active|focus|is-|has-)/.test(c) && !/\d{3,}/.test(c)).slice(0, 2);
            if (classes.length) part += '.' + classes.map(esc).join('.');
          }
          const parent = node.parentElement;
          if (parent) {
            let alike = [];
            try { alike = Array.from(parent.children).filter((c) => c.matches(part)); } catch (e) {}
            if (alike.length > 1) {
              const sameTag = Array.from(parent.children).filter((c) => c.localName === node.localName);
              part += ':nth-of-type(' + (sameTag.indexOf(node) + 1) + ')';
            }
          }
          parts.unshift(part);
          const sel = parts.join(' > ');
          if (unique(sel)) return sel;
          node = parent;
        }
        return parts.join(' > ');
      }

      let on = false, box = null, label = null, current = null;

      function outline(el) {
        if (!box) {
          box = document.createElement('div');
          box.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483647;border:2px solid #3b82f6;background:rgba(59,130,246,0.12);border-radius:2px;box-sizing:border-box;transition:all 60ms ease-out;';
          label = document.createElement('div');
          label.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483647;background:#1e3a8a;color:#fff;font:11px -apple-system,system-ui,sans-serif;padding:2px 6px;border-radius:4px;max-width:60vw;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;';
          document.documentElement.appendChild(box);
          document.documentElement.appendChild(label);
        }
        const r = el.getBoundingClientRect();
        box.style.left = r.left + 'px'; box.style.top = r.top + 'px';
        box.style.width = r.width + 'px'; box.style.height = r.height + 'px';
        label.textContent = el.localName + (el.id ? '#' + el.id : '') + '  ' + Math.round(r.width) + '×' + Math.round(r.height);
        label.style.left = Math.max(0, r.left) + 'px';
        label.style.top = (r.top > 22 ? r.top - 20 : r.bottom + 4) + 'px';
      }

      function clear() {
        if (box) box.remove();
        if (label) label.remove();
        box = null; label = null; current = null;
      }

      function move(e) {
        if (!on || !e.isTrusted) return;
        const el = e.target;
        if (!(el instanceof Element) || el === current) return;
        current = el;
        outline(el);
      }

      function swallow(e) {
        if (!on) return;
        e.preventDefault(); e.stopPropagation(); e.stopImmediatePropagation();
      }

      function click(e) {
        if (!on) return;
        swallow(e);
        if (!e.isTrusted) return;
        const el = e.target instanceof Element ? e.target : current;
        if (!el) return;
        const r = el.getBoundingClientRect();
        let html = el.outerHTML || '';
        if (html.length > 1000) html = html.slice(0, 1000);
        const text = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 200);
        const message = {type: 'pick', selector: selector(el), tag: el.localName, text: text, html: html,
                         rect: {x: r.left, y: r.top, width: r.width, height: r.height}, url: location.href};
        stop();
        // After the outline is gone from the screen, so a picture of the element doesn't show it.
        requestAnimationFrame(() => requestAnimationFrame(() => post(message)));
      }

      function key(e) {
        if (!on || e.key !== 'Escape') return;
        swallow(e);
        stop();
        post({type: 'cancel'});
      }

      const swallowed = ['mousedown', 'mouseup', 'pointerdown', 'pointerup', 'dblclick', 'contextmenu', 'auxclick'];

      function start() {
        if (on) return;
        on = true;
        document.addEventListener('mousemove', move, true);
        document.addEventListener('mouseover', move, true);
        document.addEventListener('click', click, true);
        document.addEventListener('keydown', key, true);
        swallowed.forEach((type) => document.addEventListener(type, swallow, true));
        document.documentElement.style.cursor = 'crosshair';
      }

      function stop() {
        if (!on) return;
        on = false;
        document.removeEventListener('mousemove', move, true);
        document.removeEventListener('mouseover', move, true);
        document.removeEventListener('click', click, true);
        document.removeEventListener('keydown', key, true);
        swallowed.forEach((type) => document.removeEventListener(type, swallow, true));
        document.documentElement.style.cursor = '';
        clear();
      }

      window.__aiStudioPicker = {start, stop, selector};
    })();
    """#

    @MainActor static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world)
    }
}
