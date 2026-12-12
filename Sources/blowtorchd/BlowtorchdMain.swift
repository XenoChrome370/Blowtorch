import BlowtorchCore

@main
struct BlowtorchdMain {
    static func main() {
        // The daemon owns the AppKit run loop; `run()` never returns.
        MainActor.assumeIsolated {
            Daemon.run()
        }
    }
}
