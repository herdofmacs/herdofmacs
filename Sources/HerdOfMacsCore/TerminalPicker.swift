import CProcess
import Foundation

/// Why `herd` may not ask anything now, or nil when it may. Scripts and CI set these variables.
func promptRefusal(input: Int32 = STDIN_FILENO, _ environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    promptRefusal(by: environment) ?? (isatty(input) == 1 ? nil : "There is no terminal, so herd asks nothing")
}
/// The variables alone, for a command whose own stdin is a pipe.
func promptRefusal(by environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    for name in ["CI", "NONINTERACTIVE"] where !["", "0", "false"].contains((environment[name] ?? "").lowercased()) {
        return "\(name) is set, so herd asks nothing"
    }
    if environment["DEBIAN_FRONTEND"]?.lowercased() == "noninteractive" { return "DEBIAN_FRONTEND is noninteractive, so herd asks nothing" }
    return nil
}

/// Lists numbered choices on the terminal and returns the index picked by
/// number or by name. Enter alone or Ctrl-C cancels.
func promptForChoice(_ choices: [String], notes: [String] = [], question: String, input: Int32 = STDIN_FILENO) throws -> Int {
    if let refusal = promptRefusal(input: input) {
        throw VitalsError("\(refusal). Pass the answer to \"\(question)\" in the command. Choices: " + choices.joined(separator: ", "))
    }
    let list = choices.enumerated().map { "  \($0.offset + 1)  \($0.element)" + (notes.isEmpty || notes[$0.offset].isEmpty ? "" : terminalColor(notes[$0.offset], 90, fd: STDERR_FILENO)) }.joined(separator: "\n")
    let answer = try readAnswer("\n\(list)\n\n\(question) Number or name, Enter to cancel: ", input: input)
    if let match = choices.firstIndex(where: { $0.lowercased() == answer.lowercased() }) { return match }
    guard let number = Int(answer), (1...choices.count).contains(number) else {
        throw VitalsError("\(answer) is not one of the choices; nothing was done")
    }
    return number - 1
}

/// Asks for one line of text. Enter alone or Ctrl-C cancels.
func promptForLine(_ question: String, input: Int32 = STDIN_FILENO) throws -> String {
    if let refusal = promptRefusal(input: input) { throw VitalsError("\(refusal). Pass the answers in the command instead.") }
    return try readAnswer(question, input: input)
}

private func readAnswer(_ prompt: String, input: Int32) throws -> String {
    FileHandle.standardError.write(Data(prompt.utf8))
    // The signal handler can run on another thread, so a blocked read would miss Ctrl-C.
    var ready = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
    while mv_cancelled() == 0, poll(&ready, 1, 100) <= 0 {}
    guard mv_cancelled() == 0 else { throw VitalsError("Cancelled; nothing was done") }
    var line = [UInt8](repeating: 0, count: 1024)
    let count = read(input, &line, line.count)
    let answer = String(decoding: line.prefix(max(0, count)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !answer.isEmpty else { throw VitalsError("Cancelled; nothing was done") }
    return answer
}
