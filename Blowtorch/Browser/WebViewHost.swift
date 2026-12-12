import SwiftUI
import WebKit

/// NSViewRepresentable wrapper around a live `WKWebView` owned by `TabManager`.
struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    var showsFocusStripe = false
    var onInteract: (() -> Void)? = nil

    func makeNSView(context: Context) -> NSView {
        // Container absorbs Auto Layout; WKWebView is autoresized inside to avoid
        // SwiftUI ↔ AppKit constraint fights that abort the process.
        let container = WKContainerView()
        container.onInteract = onInteract
        container.setFocusStripe(showsFocusStripe)
        container.embed(webView)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let container = nsView as? WKContainerView else { return }
        container.onInteract = onInteract
        container.setFocusStripe(showsFocusStripe)
        // Reattach a page this host still owns after it was detached. A web
        // view that already moved to another window stays there.
        let ownsIt = container.webView === webView
        let detached = webView.window == nil && webView.superview == nil
        if !ownsIt || detached {
            container.embed(webView)
        }
    }
}

private final class WKContainerView: NSView {
    private(set) weak var webView: WKWebView?
    var onInteract: (() -> Void)?
    private var focusStripe: NSView?

    override var wantsDefaultClipping: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
        // The hosting window is already layer-backed, so this view gets a layer
        // too. Never means that layer is not given its own backing store.
        // WKWebView owns the only surface this container needs.
        layerContentsRedrawPolicy = .never
        canDrawSubviewsIntoLayer = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func embed(_ webView: WKWebView) {
        if webView.isHidden {
            webView.isHidden = false
        }
        if self.webView === webView, webView.superview === self {
            if let focusStripe {
                addSubview(focusStripe)
            }
            return
        }
        // Only detach a page this container still owns. A tab moving to another
        // window keeps its web view; pulling it back here would blank that window.
        if let current = self.webView, current.superview === self {
            current.removeFromSuperview()
        }
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = bounds
        addSubview(webView)
        self.webView = webView
        if let focusStripe {
            addSubview(focusStripe)
        }
    }

    func setFocusStripe(_ visible: Bool) {
        if visible {
            let stripe = focusStripe ?? FocusStripeView(frame: .zero)
            if stripe.superview !== self {
                addSubview(stripe)
            }
            focusStripe = stripe
            positionFocusStripe()
        } else if let stripe = focusStripe {
            stripe.removeFromSuperview()
            focusStripe = nil
        }
    }

    private func positionFocusStripe() {
        guard let focusStripe else { return }
        focusStripe.frame = NSRect(x: 0, y: max(0, bounds.height - 2), width: bounds.width, height: 2)
    }

    private var clickMonitor: Any?

    override func layout() {
        super.layout()
        // Clipping or drawing the page into this view would rasterize it into
        // a second surface. Split view has two of these side by side.
        canDrawSubviewsIntoLayer = false
        layer?.masksToBounds = false
        if let webView, webView.superview === self {
            webView.frame = bounds
        }
        positionFocusStripe()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        canDrawSubviewsIntoLayer = false
        layer?.masksToBounds = false
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        guard window != nil else { return }
        // hitTest often runs before NSApp.currentEvent is the mouse-down, so a
        // click on the page never focused the pane. A local monitor sees the
        // event NSApp is about to deliver, including clicks sent to this window.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let local = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(local) else { return event }
            let interact = self.onInteract
            DispatchQueue.main.async { interact?() }
            return event
        }
    }

    deinit {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
        }
    }
}

/// Two points at the top of a split pane. Hits fall through to the page.
/// A full-size overlay above the web view would composite the whole pane.
private final class FocusStripeView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.backgroundColor = NSColor.controlAccentColor.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = NSColor.controlAccentColor.cgColor
    }
}
