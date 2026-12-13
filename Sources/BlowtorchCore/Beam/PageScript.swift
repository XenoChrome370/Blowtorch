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
          return 'ok';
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
}
