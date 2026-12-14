import Foundation
import WebKit

/// Walks the live DOM and returns the nodes Swift turns into a beam.
/// The walk prefers `article` / `main`, skips hidden nodes, and stamps
/// `data-bt-key` so a later call can address each node.
///
/// Accessibility metadata is best effort: native HTML state and the ARIA
/// attributes the DOM exposes. WebKit's full accessibility tree is not part of
/// its public web-content API, so "absent" means "the DOM did not say", never
/// "the user agent proved false".
enum BeamExtractor {
    static let walkScript = ##"""
    (() => {
      const skip = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "SVG", "TEMPLATE", "HEAD", "IFRAME"]);
      document.querySelectorAll("[data-bt-key], [data-bt-block]").forEach((el) => {
        el.removeAttribute("data-bt-key");
        el.removeAttribute("data-bt-block");
      });
      document.querySelectorAll("[data-bt-form]").forEach((el) => el.removeAttribute("data-bt-form"));
      const root = document.querySelector("article")
        || document.querySelector("[role=main]")
        || document.querySelector("main")
        || document.body;
      if (!root) return JSON.stringify({ nodes: [], forms: [] });
      const narrowed = root !== document.body;
      const out = [];
      const forms = [];
      const formKeys = new Map();
      let n = 0;

      document.querySelectorAll("form").forEach((form, index) => {
        const key = "f" + index;
        form.setAttribute("data-bt-form", key);
        formKeys.set(form, key);
        forms.push({
          key: key,
          id: form.getAttribute("id") || null,
          name: form.getAttribute("name") || null,
          action: form.getAttribute("action") || null,
          method: (form.getAttribute("method") || "get").toLowerCase()
        });
      });

      function hidden(el) {
        if (el.hidden) return true;
        if (el.getAttribute("aria-hidden") === "true") return true;
        const style = window.getComputedStyle(el);
        return style.display === "none" || style.visibility === "hidden";
      }

      function text(el) {
        return (el.innerText || el.textContent || "").replace(/\s+/g, " ").trim();
      }

      function labelledBy(el) {
        const ids = (el.getAttribute("aria-labelledby") || "").split(/\s+/).filter(Boolean);
        if (!ids.length) return "";
        return ids.map((id) => {
          const target = document.getElementById(id);
          return target ? text(target) : "";
        }).filter(Boolean).join(" ").trim();
      }

      function explicitLabels(el) {
        const parts = [];
        if (el.labels) {
          for (const label of el.labels) {
            const value = text(label);
            if (value) parts.push(value);
          }
        }
        const id = el.getAttribute("id");
        if (!parts.length && id) {
          const lab = document.querySelector('label[for="' + CSS.escape(id) + '"]');
          if (lab) {
            const value = text(lab);
            if (value) parts.push(value);
          }
        }
        return parts.join(" ").trim();
      }

      function nameOf(el) {
        const labelled = labelledBy(el);
        if (labelled) return labelled;
        const label = explicitLabels(el);
        if (label) return label;
        const aria = el.getAttribute("aria-label");
        if (aria && aria.trim()) return aria.trim();
        if (el.tagName === "IMG") {
          const alt = el.getAttribute("alt");
          if (alt && alt.trim()) return alt.trim();
        }
        const placeholder = el.getAttribute("placeholder");
        if (placeholder && placeholder.trim()) return placeholder.trim();
        const title = el.getAttribute("title");
        if (title && title.trim()) return title.trim();
        return text(el);
      }

      function descriptionOf(el, name) {
        const ids = (el.getAttribute("aria-describedby") || "").split(/\s+/).filter(Boolean);
        const described = ids.map((id) => {
          const target = document.getElementById(id);
          return target ? text(target) : "";
        }).filter(Boolean).join(" ").trim();
        if (described) return described;
        const title = el.getAttribute("title");
        if (title && title.trim() && title.trim() !== name) return title.trim();
        return null;
      }

      function formKeyOf(el) {
        const form = el.form || (el.closest ? el.closest("form") : null);
        return form ? (formKeys.get(form) || form.getAttribute("data-bt-form") || null) : null;
      }

      function isSensitive(el) {
        if (el.getAttribute("data-bt-sensitive") === "true") return true;
        const type = (el.type || "").toLowerCase();
        if (type === "password") return true;
        const autocomplete = (el.getAttribute("autocomplete") || "").toLowerCase();
        if (autocomplete.includes("password") || autocomplete.includes("one-time-code")) return true;
        const hint = ((el.getAttribute("name") || "") + " "
          + (el.getAttribute("id") || "") + " "
          + (el.getAttribute("aria-label") || "")).toLowerCase();
        return /(password|passwd|passcode|secret|api[-_]?key|access[-_]?token|refresh[-_]?token|cvv|cvc|credit[-_]?card|card[-_]?number|ssn|social[-_]?security)/.test(hint);
      }

      function roleOf(el) {
        const explicit = (el.getAttribute("role") || "").toLowerCase().trim();
        const tag = el.tagName;
        const type = (el.type || "").toLowerCase();
        if (explicit) {
          // Keep the emission set close to v1.0 so existing block ids do not
          // shift. ARIA state is still reported on the controls we already
          // emitted; unfamiliar roles are left to their children.
          if (explicit === "button") return "button";
          if (explicit === "link" && el.hasAttribute("href")) return "link";
          if (explicit === "textbox" || explicit === "searchbox") return "textbox";
          if (explicit === "dialog" || explicit === "alertdialog") return "dialog";
          return null;
        }
        if (tag === "A" && el.hasAttribute("href")) return "link";
        if (tag === "BUTTON" || (tag === "INPUT" && ["submit", "button", "reset", "image"].includes(type))) return "button";
        if (tag === "SELECT") return "select";
        if (tag === "INPUT" && type === "file") return "file";
        if (tag === "TEXTAREA") return "textbox";
        if (tag === "INPUT" && type === "checkbox") return "checkbox";
        if (tag === "INPUT" && type === "radio") return "radio";
        if (tag === "INPUT" && !["hidden", "submit", "button", "reset", "image", "file", "checkbox", "radio"].includes(type)) return "textbox";
        if (tag === "DIALOG") return el.open ? "dialog" : null;
        return null;
      }

      function validityOf(el) {
        if (el.willValidate === undefined || !el.willValidate) return { validity: null, message: null, missing: null };
        let valid = true;
        let missing = false;
        try {
          valid = el.validity ? el.validity.valid : true;
          missing = el.validity ? el.validity.valueMissing === true : false;
        } catch (e) { valid = true; }
        let message = null;
        try { message = el.validationMessage || null; } catch (e) { message = null; }
        return { validity: valid ? "valid" : "invalid", message: message, missing: missing || null };
      }

      function filledOf(el, role) {
        if (role === "checkbox" || role === "radio") return el.checked === true ? true : null;
        if (!("value" in el)) return null;
        return String(el.value || "").length > 0 ? true : null;
      }

      function isSubmit(el, role) {
        if (role !== "button") return null;
        const tag = el.tagName;
        const type = (el.type || "").toLowerCase();
        if (tag === "INPUT" && (type === "submit" || type === "image")) return true;
        if (tag === "BUTTON" && (type === "" || type === "submit")) return el.form ? true : false;
        return false;
      }

      function emit(el, role, extra) {
        const key = "k" + (n++);
        el.setAttribute("data-bt-key", key);
        const name = nameOf(el);
        const sensitive = isSensitive(el);
        const validity = validityOf(el);
        out.push({
          key: key,
          role: role,
          text: text(el),
          name: name,
          level: extra.level == null ? null : extra.level,
          href: extra.href == null ? null : extra.href,
          value: extra.value == null ? null : String(extra.value),
          options: extra.options || null,
          description: descriptionOf(el, name),
          label: explicitLabels(el) || null,
          placeholder: (el.getAttribute("placeholder") || "").trim() || null,
          inputType: (el.type || "").toLowerCase() || null,
          required: el.required === true || el.getAttribute("aria-required") === "true" ? true : null,
          disabled: el.disabled === true || el.getAttribute("aria-disabled") === "true" ? true : null,
          checked: (role === "checkbox" || role === "radio" || el.getAttribute("aria-checked") != null)
            ? (el.getAttribute("aria-checked") === "true" || el.checked === true) : null,
          selected: el.getAttribute("aria-selected") == null ? null : el.getAttribute("aria-selected") === "true",
          expanded: el.getAttribute("aria-expanded") == null ? null : el.getAttribute("aria-expanded") === "true",
          pressed: el.getAttribute("aria-pressed") == null ? null : el.getAttribute("aria-pressed") === "true",
          readOnly: el.readOnly === true ? true : null,
          sensitive: sensitive ? true : null,
          formKey: formKeyOf(el),
          submit: isSubmit(el, role),
          validity: validity.validity,
          validationMessage: validity.message,
          filled: filledOf(el, role),
          missing: validity.missing,
          modal: role === "dialog" && (el.getAttribute("aria-modal") === "true" || el.tagName === "DIALOG") ? true : null
        });
      }

      function extras(el, role) {
        const extra = {};
        if (role === "link") extra.href = el.href || el.getAttribute("href");
        if (["textbox", "checkbox", "radio", "file"].includes(role)) {
          extra.value = isSensitive(el) ? "" : (el.value || "");
        }
        if (role === "select") {
          extra.value = el.value || "";
          extra.options = Array.from(el.options).map((o) => o.label || o.text || o.value);
        }
        return extra;
      }

      function walkControls(el) {
        for (const child of el.children) {
          if (skip.has(child.tagName) || hidden(child)) continue;
          if (roleOf(child)) walk(child);
          else walkControls(child);
        }
      }

      function isChrome(el) {
        if (narrowed) return false;
        const role = el.getAttribute("role");
        return el.tagName === "NAV" || el.tagName === "FOOTER" || el.tagName === "HEADER"
          || role === "navigation" || role === "contentinfo";
      }

      function walk(el) {
        if (!el || el.nodeType !== 1) return;
        if (skip.has(el.tagName) || hidden(el)) return;
        if (isChrome(el)) {
          walkControls(el);
          return;
        }
        const role = roleOf(el);
        if (role) {
          emit(el, role, extras(el, role));
          // A dialog is a container as well as a landmark: keep walking it so
          // its controls remain addressable, matching the v1.0 walk.
          if (role !== "dialog") return;
        }
        const tag = el.tagName;
        if (/^H[1-6]$/.test(tag)) {
          emit(el, "heading", { level: Number(tag[1]) });
          walkControls(el);
          return;
        }
        if (tag === "P" || tag === "PRE" || tag === "BLOCKQUOTE" || tag === "FIGCAPTION") {
          if (text(el)) emit(el, "paragraph", {});
          walkControls(el);
          return;
        }
        if (tag === "LI") {
          if (text(el)) emit(el, "listitem", {});
          for (const child of el.children) walk(child);
          return;
        }
        const kids = Array.from(el.children).filter((child) => !skip.has(child.tagName) && !hidden(child));
        if (!kids.length) {
          if (text(el)) emit(el, "paragraph", {});
          return;
        }
        const before = out.length;
        for (const child of kids) walk(child);
        if (out.length === before && text(el)) emit(el, "paragraph", {});
      }

      walk(root);
      return JSON.stringify({ nodes: out, forms: forms });
    })()
    """##

    @MainActor
    static func walk(_ webView: WKWebView) async -> (nodes: [RawNode], forms: [RawForm], html: String)? {
        do {
            let value = try await webView.evaluateJavaScript(walkScript)
            guard let json = value as? String, let data = json.data(using: .utf8) else { return nil }
            let decoded = try JSONDecoder().decode(Extraction.self, from: data)
            let htmlValue = try await webView.evaluateJavaScript(
                "document.documentElement ? document.documentElement.outerHTML : ''"
            )
            let html = htmlValue as? String ?? ""
            return (decoded.nodes, decoded.forms ?? [], html)
        } catch {
            return nil
        }
    }

    private struct Extraction: Decodable {
        var nodes: [RawNode]
        var forms: [RawForm]?
    }
}
