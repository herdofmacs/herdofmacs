import Foundation
import HerdOfMacsCore
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@main
struct Herd {
    static func main() async {
        do {
            let status = try await Application.run(arguments: Array(CommandLine.arguments.dropFirst()), executableName: URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent)
            exit(status)
        } catch {
            Application.report(error)
            exit(1)
        }
    }
}
