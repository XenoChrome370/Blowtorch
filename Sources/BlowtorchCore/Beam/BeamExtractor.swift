import Foundation
import WebKit

/// Walks the live DOM and returns the nodes Swift turns into a beam.
/// The walk prefers `article` / `main`, skips hidden nodes, and stamps
/// `data-bt-key` so a later call can address each node.
enum BeamExtractor {
    static let walkScript = ##"""
    (() => {
      const skip = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "SVG", "TEMPLATE", "HEAD", "IFRAME"]);
      document.querySelectorAll("[data-bt-key], [data-bt-block]").forEach((el) => {
        el.removeAttribute("data-bt-key");
        el.removeAttribute("data-bt-block");
      });
      const root = document.querySelector("article")
        || document.querySelector("[role=main]")
        || document.querySelector("main")
        || document.body;
      if (!root) return JSON.stringify([]);
      const narrowed = root !== document.body;
      const out = [];
      let n = 0;

      function hidden(el) {
        if (el.hidden) return true;
        if (el.getAttribute("aria-hidden") === "true") return true;
        const style = window.getComputedStyle(el);
        return style.display === "none" || style.visibility === "hidden";
      }

      function text(el) {
        return (el.innerText || el.textContent || "").replace(/\s+/g, " ").trim();
      }

      function nameOf(el) {
        const labelled = el.getAttribute("aria-label");
        if (labelled && labelled.trim()) return labelled.trim();
        if (el.labels && el.labels.length) return text(el.labels[0]);
        const id = el.getAttribute("id");
        if (id) {
          const lab = document.querySelector('label[for="' + CSS.escape(id) + '"]');
          if (lab) return text(lab);
        }
        const placeholder = el.getAttribute("placeholder");
        if (placeholder && placeholder.trim()) return placeholder.trim();
        return text(el);
      }

      function emit(el, role, extra) {
        const key = "k" + (n++);
        el.setAttribute("data-bt-key", key);
        out.push({
          key: key,
          role: role,
          text: text(el),
          name: nameOf(el),
          level: extra.level == null ? null : extra.level,
          href: extra.href == null ? null : extra.href,
          value: extra.value == null ? null : String(extra.value),
          options: extra.options || null
        });
      }

      function controlRole(el) {
        const tag = el.tagName;
        const type = (el.type || "").toLowerCase();
        if (tag === "A" && el.hasAttribute("href")) return "link";
        if (tag === "BUTTON" || (tag === "INPUT" && ["submit", "button", "reset", "image"].includes(type))) return "button";
        if (tag === "SELECT") return "select";
        if (tag === "INPUT" && type === "file") return "file";
        if (tag === "TEXTAREA") return "textbox";
        if (tag === "INPUT" && ["checkbox"].includes(type)) return "checkbox";
        if (tag === "INPUT" && type === "radio") return "radio";
        if (tag === "INPUT" && !["hidden", "submit", "button", "reset", "image", "file", "checkbox", "radio"].includes(type)) return "textbox";
        const role = el.getAttribute("role");
        if (role === "button") return "button";
        if (role === "link" && el.hasAttribute("href")) return "link";
        if (role === "textbox") return "textbox";
        return null;
      }

      function extras(el, role) {
        const extra = {};
        if (role === "link") extra.href = el.href || el.getAttribute("href");
        if (role === "textbox" || role === "checkbox" || role === "radio" || role === "file") extra.value = el.value || "";
        if (role === "select") {
          extra.value = el.value || "";
          extra.options = Array.from(el.options).map((o) => o.label || o.text || o.value);
        }
        return extra;
      }

      function walkControls(el) {
        for (const child of el.children) {
          if (skip.has(child.tagName) || hidden(child)) continue;
          if (controlRole(child)) walk(child);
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
        if ((el.tagName === "DIALOG" && el.open) || el.getAttribute("role") === "dialog") {
          emit(el, "dialog", {});
        }
        const role = controlRole(el);
        if (role) {
          emit(el, role, extras(el, role));
          return;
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
      return JSON.stringify(out);
    })()
    """##

    @MainActor
    static func walk(_ webView: WKWebView) async -> (nodes: [RawNode], html: String)? {
        do {
            let value = try await webView.evaluateJavaScript(walkScript)
            guard let json = value as? String, let data = json.data(using: .utf8) else { return nil }
            let nodes = try JSONDecoder().decode([RawNode].self, from: data)
            let htmlValue = try await webView.evaluateJavaScript(
                "document.documentElement ? document.documentElement.outerHTML : ''"
            )
            let html = htmlValue as? String ?? ""
            return (nodes, html)
        } catch {
            return nil
        }
    }
}
