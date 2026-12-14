import Foundation

enum PageActionError: Error, Equatable {
    case missingBlock
    case notFile
    case notSelect
    case missingOption(String)
    case dialogOpen
    case uploadCancelled
    case script(String)
}

/// JavaScript the daemon runs inside the live page. Block ids are validated
/// before they are interpolated, so a caller cannot break out of the string.
enum PageScript {
    static func isBlockID(_ id: String) -> Bool {
        guard id.count > 1, id.first == "b" else { return false }
        let digits = id.dropFirst()
        return digits.first != "0" && digits.allSatisfy(\.isNumber)
    }

    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.append(Character(scalar))
                }
            }
        }
        out += "\""
        return out
    }

    static let keys: Set<String> = [
        "Enter", "Escape", "Tab", "Backspace", "Space",
        "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
    ]

    static func canonicalKey(_ raw: String) -> String? {
        if keys.contains(raw) { return raw }
        let lowered = raw.lowercased()
        return keys.first { $0.lowercased() == lowered }
    }

    static func stamp(_ map: [String: String]) -> String {
        let pairs = map.map { "[\(quote($0.key)), \(quote($0.value))]" }.joined(separator: ",")
        return """
        (() => {
          const map = new Map([\(pairs)]);
          document.querySelectorAll('[data-bt-block]').forEach((el) => el.removeAttribute('data-bt-block'));
          for (const [key, id] of map) {
            const el = document.querySelector('[data-bt-key="' + CSS.escape(key) + '"]');
            if (el) el.setAttribute('data-bt-block', id);
          }
          return 'ok';
        })()
        """
    }

    static func click(_ id: String) -> String {
        """
        (() => {
          const el = document.querySelector('[data-bt-block=' + \(quote(id)) + ']');
          if (!el) return 'missing';
          el.click();
          return 'ok';
        })()
        """
    }

    static func fill(_ id: String, text: String) -> String {
        """
        (() => {
          const el = document.querySelector('[data-bt-block=' + \(quote(id)) + ']');
          if (!el) return 'missing';
          const sensitive = (() => {
            try {
              const type = (el.type || '').toLowerCase();
              const autocomplete = (el.getAttribute('autocomplete') || '').toLowerCase();
              const hint = ((el.getAttribute('name') || '') + ' ' + (el.getAttribute('id') || '')).toLowerCase();
              return type === 'password' || autocomplete.includes('password')
                || /(pass(word|wd|code)?|secret|token|otp|cvv|cvc|card|ssn)/.test(hint);
            } catch (e) { return false; }
          })();
          el.focus();
          if (el.isContentEditable) {
            el.textContent = \(quote(text));
          } else if ('value' in el) {
            el.value = \(quote(text));
          } else {
            return 'not-field';
          }
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return sensitive ? 'ok-sensitive' : 'ok';
        })()
        """
    }

    static func select(_ id: String, option: String) -> String {
        """
        (() => {
          const el = document.querySelector('[data-bt-block=' + \(quote(id)) + ']');
          if (!el) return 'missing';
          if (el.tagName !== 'SELECT') return 'not-select';
          const want = \(quote(option));
          const opts = Array.from(el.options);
          let match = opts.find((o) => o.value === want || o.label === want || o.text === want);
          if (!match) {
            const lower = want.toLowerCase();
            match = opts.find((o) => (o.value || '').toLowerCase() === lower
              || (o.label || '').toLowerCase() === lower
              || (o.text || '').toLowerCase() === lower);
          }
          if (!match) return 'missing-option';
          el.value = match.value;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return 'ok';
        })()
        """
    }

    /// Trigger a file input's open panel. The daemon's `WKUIDelegate` answers
    /// that request with the paths the agent named, so the page receives them
    /// exactly as if a person had picked files.
    static func upload(_ id: String) -> String {
        """
        (() => {
          const el = document.querySelector('[data-bt-block=' + \(quote(id)) + ']');
          if (!el) return 'missing';
          if (!(el.tagName === 'INPUT' && el.type === 'file')) return 'not-file';
          el.click();
          return 'ok';
        })()
        """
    }

    /// One JavaScript expression, evaluated in the live page. The result is a
    /// JSON string so the daemon never has to guess at WebKit's `Any` bridging.
    /// With `allowNet == false`, common network entry points throw before any
    /// request leaves the page (best effort; it is not a sandbox).
    static func spark(_ expression: String, allowNet: Bool) -> String {
        let guardJS = allowNet ? "" : """
        try {
          const deny = () => { throw new Error('network disabled for spark; pass --allow-net'); };
          if (!window.__btSparkGuard) {
            window.__btSparkGuard = {
              fetch: window.fetch,
              WebSocket: window.WebSocket,
              EventSource: window.EventSource,
              beacon: navigator.sendBeacon,
              xhrOpen: XMLHttpRequest.prototype.open,
              xhrSend: XMLHttpRequest.prototype.send,
            };
            window.fetch = deny;
            window.WebSocket = function () { return deny(); };
            window.EventSource = function () { return deny(); };
            if (navigator.sendBeacon) navigator.sendBeacon = () => false;
            XMLHttpRequest.prototype.open = function () { return deny(); };
            XMLHttpRequest.prototype.send = function () { return deny(); };
          }
        } catch (e) {}
        """
        var restoreJS = ""
        if allowNet {
            restoreJS = """
            try {
              const saved = window.__btSparkGuard;
              if (saved) {
                window.fetch = saved.fetch;
                window.WebSocket = saved.WebSocket;
                window.EventSource = saved.EventSource;
                if (navigator.sendBeacon) navigator.sendBeacon = saved.beacon;
                XMLHttpRequest.prototype.open = saved.xhrOpen;
                XMLHttpRequest.prototype.send = saved.xhrSend;
                delete window.__btSparkGuard;
              }
            } catch (e) {}
            """
        }
        return """
        (() => {
          \(guardJS)
          \(restoreJS)
          try {
            const value = eval(\(quote(expression)));
            if (typeof value === 'undefined') {
              return JSON.stringify({ type: 'undefined', value: null });
            }
            if (typeof value === 'function') {
              return JSON.stringify({ type: 'function', value: null, error: 'function is not serializable' });
            }
            let normalized = null;
            try { normalized = JSON.parse(JSON.stringify(value)); }
            catch (e) { normalized = String(value); }
            return JSON.stringify({ type: typeof value, value: normalized });
          } catch (e) {
            return JSON.stringify({ type: 'error', value: null, error: String(e && e.message ? e.message : e) });
          }
        })()
        """
    }

    static func storageList(_ area: String) -> String {
        let store = area == "session" ? "sessionStorage" : "localStorage"
        return """
        (() => {
          try {
            const s = window.\(store);
            const out = {};
            for (let i = 0; i < s.length; i++) {
              const k = s.key(i);
              out[k] = s.getItem(k);
            }
            return JSON.stringify(out);
          } catch (e) { return JSON.stringify({}); }
        })()
        """
    }

    static func storageGet(_ area: String, key: String) -> String {
        let store = area == "session" ? "sessionStorage" : "localStorage"
        return """
        (() => {
          try {
            const v = window.\(store).getItem(\(quote(key)));
            return JSON.stringify({ found: v !== null, value: v });
          } catch (e) { return JSON.stringify({ found: false, value: null, error: String(e) }); }
        })()
        """
    }

    static func storageSet(_ area: String, key: String, value: String) -> String {
        let store = area == "session" ? "sessionStorage" : "localStorage"
        return """
        (() => {
          try { window.\(store).setItem(\(quote(key)), \(quote(value))); return 'ok'; }
          catch (e) { return 'error'; }
        })()
        """
    }

    static func storageDelete(_ area: String, key: String) -> String {
        let store = area == "session" ? "sessionStorage" : "localStorage"
        return """
        (() => {
          try {
            const s = window.\(store);
            if (s.getItem(\(quote(key))) === null) return 'missing';
            s.removeItem(\(quote(key)));
            return 'ok';
          } catch (e) { return 'error'; }
        })()
        """
    }

    /// Capture the DOM form state and scroll offset for Quench. Controls are
    /// addressed by document order, which the restored HTML preserves.
    static func quenchCapture() -> String {
        """
        (() => {
          try {
            const controls = Array.from(document.querySelectorAll('input,textarea,select')).map((el) => ({
              type: (el.type || el.tagName || '').toLowerCase(),
              value: ('value' in el) ? String(el.value == null ? '' : el.value) : '',
              checked: !!el.checked
            }));
            return JSON.stringify({ controls: controls, scrollX: window.scrollX || 0, scrollY: window.scrollY || 0 });
          } catch (e) {
            return JSON.stringify({ controls: [], scrollX: 0, scrollY: 0 });
          }
        })()
        """
    }

    static func quenchRestore(_ controls: [QuenchControl], scrollX: Double, scrollY: Double) -> String {
        let entries = controls.map { control in
            "{\"type\":\(quote(control.type)),\"value\":\(quote(control.value)),\"checked\":\(control.checked ? "true" : "false")}"
        }
        let array = "[" + entries.joined(separator: ",") + "]"
        return """
        (() => {
          try {
            const saved = \(array);
            const els = Array.from(document.querySelectorAll('input,textarea,select'));
            for (let i = 0; i < els.length && i < saved.length; i++) {
              const el = els[i];
              const s = saved[i];
              if (s.type === 'checkbox' || s.type === 'radio') el.checked = !!s.checked;
              else if ('value' in el) el.value = s.value;
              el.dispatchEvent(new Event('input', { bubbles: true }));
              el.dispatchEvent(new Event('change', { bubbles: true }));
            }
            window.scrollTo(\(scrollX), \(scrollY));
            return 'ok';
          } catch (e) { return 'error'; }
        })()
        """
    }

    static func press(key: String, blockID: String?) -> String {
        let target: String
        if let blockID {
            target = "document.querySelector('[data-bt-block=' + \(quote(blockID)) + ']')"
        } else {
            target = "(document.activeElement || document.body)"
        }
        return """
        (() => {
          const el = \(target);
          if (!el) return 'missing';
          const key = \(quote(key));
          const init = { key: key, bubbles: true, cancelable: true };
          el.dispatchEvent(new KeyboardEvent('keydown', init));
          el.dispatchEvent(new KeyboardEvent('keyup', init));
          if (key === 'Enter') {
            if (el.form && typeof el.form.requestSubmit === 'function') {
              try { el.form.requestSubmit(); } catch (e) { el.form.submit(); }
            } else if (el.tagName === 'BUTTON' || el.tagName === 'A') {
              el.click();
            }
          }
          return 'ok';
        })()
        """
    }

    // MARK: - Diagnostics

    /// Installed at document start when `diagnostics_hook` is enabled. It only
    /// records a capped ring buffer of console errors/warnings and uncaught
    /// exceptions. No timers, network calls, or page content are collected.
    static let diagnosticsHook = ##"""
    (() => {
      if (window.__btDiag) return;
      const limit = 40;
      const cap = (value) => {
        try {
          const text = String(value);
          return text.length > 500 ? text.slice(0, 500) + '…' : text;
        } catch (e) { return '<unprintable>'; }
      };
      const state = { errors: [], warnings: [], limit: limit };
      window.__btDiag = state;
      const push = (list, entry) => {
        list.push(entry);
        if (list.length > limit) list.shift();
      };
      const originalError = console.error ? console.error.bind(console) : null;
      const originalWarn = console.warn ? console.warn.bind(console) : null;
      if (originalError) {
        console.error = function () {
          const message = Array.prototype.map.call(arguments, cap).join(' ');
          push(state.errors, { kind: 'console', message: message, at: Date.now() });
          return originalError.apply(console, arguments);
        };
      }
      if (originalWarn) {
        console.warn = function () {
          const message = Array.prototype.map.call(arguments, cap).join(' ');
          push(state.warnings, { kind: 'console', message: message, at: Date.now() });
          return originalWarn.apply(console, arguments);
        };
      }
      window.addEventListener('error', (event) => {
        push(state.errors, {
          kind: 'error',
          message: cap(event && event.message ? event.message : 'script error'),
          source: event && event.filename ? cap(event.filename) : null,
          line: event && event.lineno ? event.lineno : null,
          at: Date.now()
        });
      }, true);
      window.addEventListener('unhandledrejection', (event) => {
        const reason = event && event.reason;
        push(state.errors, {
          kind: 'rejection',
          message: cap(reason && reason.message ? reason.message : reason),
          at: Date.now()
        });
      }, true);
    })();
    """##

    /// One bounded snapshot for `bt diagnose`. Resource entries are Performance
    /// Timing data only: WebKit's public API does not expose request/response
    /// bodies or a complete network failure list.
    static func navigationTiming() -> String {
        ##"""
        (() => {
          try {
            const nav = performance.getEntriesByType('navigation')[0];
            if (!nav) return '{}';
            const ms = (start, end) => {
              const a = Number(start), b = Number(end);
              return Number.isFinite(a) && Number.isFinite(b) && b >= a ? Math.round(b - a) : 0;
            };
            return JSON.stringify({
              dns_ms: ms(nav.domainLookupStart, nav.domainLookupEnd),
              connect_ms: ms(nav.connectStart, nav.connectEnd),
              tls_ms: Number(nav.secureConnectionStart) > 0
                ? ms(nav.secureConnectionStart, nav.connectEnd) : 0,
              ttfb_ms: ms(nav.requestStart, nav.responseStart)
            });
          } catch (e) { return '{}'; }
        })()
        """##
    }

    static func diagnostics() -> String {
        ##"""
        (() => {
          const round = (value) => Math.round(Number(value) || 0);
          const cap = (value, max) => {
            try { const text = String(value); return text.length > max ? text.slice(0, max) : text; }
            catch (e) { return ''; }
          };
          const cleanURL = (value) => {
            try {
              const url = new URL(value);
              url.search = '';
              url.hash = '';
              return cap(url.href, 500);
            } catch (e) { return cap(value, 500); }
          };
          let resources = [];
          try {
            resources = performance.getEntriesByType('resource').slice(0, 200).map((entry) => {
              const item = {
                name: cleanURL(entry.name),
                initiator: entry.initiatorType || null,
                start_ms: round(entry.startTime),
                duration_ms: round(entry.duration),
                transfer_bytes: Number.isFinite(entry.transferSize) ? entry.transferSize : null,
                encoded_bytes: Number.isFinite(entry.encodedBodySize) ? entry.encodedBodySize : null,
                decoded_bytes: Number.isFinite(entry.decodedBodySize) ? entry.decodedBodySize : null
              };
              if (entry.responseStatus) item.status = entry.responseStatus;
              if (entry.renderBlockingStatus) item.render_blocking = entry.renderBlockingStatus;
              return item;
            });
          } catch (e) { resources = []; }

          let navigation = null;
          try {
            const nav = performance.getEntriesByType('navigation')[0];
            if (nav) {
              navigation = {
                start_ms: round(nav.startTime),
                response_start_ms: round(nav.responseStart),
                response_end_ms: round(nav.responseEnd),
                dom_content_loaded_ms: round(nav.domContentLoadedEventEnd),
                load_ms: round(nav.loadEventEnd),
                duration_ms: round(nav.duration),
                transfer_bytes: Number.isFinite(nav.transferSize) ? nav.transferSize : null
              };
            }
          } catch (e) { navigation = null; }

          const diag = window.__btDiag || null;
          const errors = diag ? diag.errors.slice() : [];
          const warnings = diag ? diag.warnings.slice() : [];
          let title = '';
          try { title = document.title || ''; } catch (e) { title = ''; }
          let stamped = 0;
          try { stamped = document.querySelectorAll('[data-bt-block]').length; } catch (e) { stamped = 0; }
          let bodyText = '';
          try { bodyText = (document.body && (document.body.innerText || '')) || ''; } catch (e) { bodyText = ''; }
          return JSON.stringify({
            url: location.href,
            title: title,
            ready_state: document.readyState,
            content_type: document.contentType || null,
            charset: document.characterSet || null,
            visibility: document.visibilityState || null,
            body_text_length: bodyText.length,
            stamped_blocks: stamped,
            instrumented: diag !== null,
            console: { errors: errors, warnings: warnings },
            navigation: navigation,
            resources: resources
          });
        })()
        """##
    }
}
