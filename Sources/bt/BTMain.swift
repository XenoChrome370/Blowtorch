import Foundation

@main
struct BTMain {
    static func main() {
        let status = CLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
        exit(status)
    }
}
