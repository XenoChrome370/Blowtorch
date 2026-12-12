import SwiftUI
import WebKit

/// Find-in-page strip. Flat fill, no blur, so it stays cheap over the page.
struct FindBar: View {
    @ObservedObject var tabs: TabManager
    @Binding var isPresented: Bool
    var palette: ChromePalette = .standard
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var matchFound: Bool?
    @State private var pendingFind: Task<Void, Never>?
    @State private var findToken = 0
    @State private var searchedWebView: WKWebView?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.secondaryLabel)

            TextField("Find in page", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(palette.label)
                .focused($focused)
                .onSubmit { find(backwards: false) }

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.tertiaryLabel)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear")
            }

            if let matchFound {
                Text(matchFound ? "Found" : "No matches")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(matchFound ? AnyShapeStyle(palette.secondaryLabel) : AnyShapeStyle(Color.orange))
                    .frame(minWidth: 72, alignment: .trailing)
                    .transition(.opacity)
            }

            HStack(spacing: 0) {
                ChromeIconButton(
                    systemName: "chevron.up",
                    help: "Previous (⇧⌘G)",
                    disabled: query.isEmpty,
                    foreground: palette.secondaryLabel,
                    disabledForeground: palette.tertiaryLabel,
                    hoverFill: palette.hover
                ) {
                    find(backwards: true)
                }
                ChromeIconButton(
                    systemName: "chevron.down",
                    help: "Next (⌘G)",
                    disabled: query.isEmpty,
                    foreground: palette.secondaryLabel,
                    disabledForeground: palette.tertiaryLabel,
                    hoverFill: palette.hover
                ) {
                    find(backwards: false)
                }
            }

            ChromeIconButton(
                systemName: "xmark",
                help: "Close (⎋)",
                foreground: palette.secondaryLabel,
                hoverFill: palette.hover
            ) {
                dismiss()
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .frame(maxWidth: 380)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.panel)
                .shadow(color: Color.black.opacity(palette.isPrivate ? 0.35 : 0.12), radius: 8, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.separator, lineWidth: 1)
        )
        .onAppear {
            focused = true
            if !query.isEmpty { find(backwards: false) }
        }
        .onChange(of: query) { _, newValue in
            pendingFind?.cancel()
            findToken += 1
            let token = findToken
            clearSearchedHighlight()
            matchFound = nil
            if newValue.isEmpty {
                return
            }
            // A short pause keeps WKWebView.find off the per-keystroke path.
            pendingFind = Task {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, token == findToken else { return }
                find(backwards: false, token: token)
            }
        }
        .onChange(of: tabs.activeTabID) { _, _ in
            findToken += 1
            clearSearchedHighlight()
            matchFound = nil
            if isPresented, !query.isEmpty {
                find(backwards: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .blowtorchFindNext)) { note in
            if let manager = note.object as? TabManager, manager !== tabs { return }
            if note.object == nil, FocusedBrowser.tabs !== tabs { return }
            guard isPresented else { return }
            find(backwards: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .blowtorchFindPrevious)) { note in
            if let manager = note.object as? TabManager, manager !== tabs { return }
            if note.object == nil, FocusedBrowser.tabs !== tabs { return }
            guard isPresented else { return }
            find(backwards: true)
        }
        .onExitCommand {
            dismiss()
        }
        .onDisappear {
            pendingFind?.cancel()
            pendingFind = nil
            findToken += 1
            clearSearchedHighlight()
        }
        .animation(.easeOut(duration: 0.12), value: matchFound)
    }

    private func find(backwards: Bool, token: Int? = nil) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            matchFound = nil
            return
        }
        let activeToken: Int
        if let token {
            activeToken = token
        } else {
            findToken += 1
            activeToken = findToken
        }
        let tabID = tabs.activeTabID
        let webView = tabs.activeWebView()
        if let previous = searchedWebView, previous !== webView {
            tabs.clearFindHighlight(in: previous)
        }
        searchedWebView = webView
        tabs.findInActiveTab(trimmed, backwards: backwards) { found in
            guard activeToken == findToken, tabID == tabs.activeTabID else { return }
            matchFound = found
        }
    }

    private func clearSearchedHighlight() {
        if let searchedWebView {
            tabs.clearFindHighlight(in: searchedWebView)
            self.searchedWebView = nil
        } else {
            tabs.clearFindHighlight()
        }
    }

    private func dismiss() {
        pendingFind?.cancel()
        pendingFind = nil
        findToken += 1
        clearSearchedHighlight()
        isPresented = false
        DispatchQueue.main.async {
            tabs.activeWebView()?.window?.makeFirstResponder(tabs.activeWebView())
        }
    }
}
