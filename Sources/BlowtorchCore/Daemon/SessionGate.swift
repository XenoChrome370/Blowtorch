import Foundation

/// Serializes requests that touch the same live session. WebKit navigation and
/// extraction are multi-step async operations; two overlapping requests to one
/// session would otherwise overwrite its navigation continuation and strand the
/// first caller. The gate is per session, so different sessions stay concurrent.
@MainActor
final class SessionGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isIdle: Bool { !busy && waiters.isEmpty }

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    /// Transfer the slot to the next waiter rather than clearing and waking it,
    /// so no request can slip in between.
    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
