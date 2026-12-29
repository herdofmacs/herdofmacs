import CProcess
import Foundation

/// Lists numbered choices on the terminal and returns the index picked by
/// number or by name. Enter alone or Ctrl-C cancels.
func promptForChoice(_ choices: [String], notes: [String] = [], question: String, input: Int32 = STDIN_FILENO) throws -> Int {
    let list = choices.enumerated().map { "  \($0.offset + 1)  \($0.element)" + (notes.isEmpty ? "" : notes[$0.offset]) }.joined(separator: "\n")
    FileHandle.standardError.write(Data("\n\(list)\n\n\(question) Number or name, Enter to cancel: ".utf8))
    // The signal handler can run on another thread, so a blocked read would miss Ctrl-C.
    var ready = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
    while mv_cancelled() == 0, poll(&ready, 1, 100) <= 0 {}
    guard mv_cancelled() == 0 else { throw VitalsError("Cancelled; nothing was done") }
    var line = [UInt8](repeating: 0, count: 1024)
    let count = read(input, &line, line.count)
    let answer = String(decoding: line.prefix(max(0, count)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !answer.isEmpty else { throw VitalsError("Cancelled; nothing was done") }
    if let match = choices.firstIndex(where: { $0.lowercased() == answer.lowercased() }) { return match }
    guard let number = Int(answer), (1...choices.count).contains(number) else {
        throw VitalsError("\(answer) is not one of the choices; nothing was done")
    }
    return number - 1
}
