import XCTest
import CProcess
@testable import HerdOfMacsCore

final class PasswordPromptTests: XCTestCase {
    override class func setUp() { super.setUp(); allowPrompts() }
    func testNothingIsAskedInCIOrWithoutATerminal() throws {
        var master: Int32 = -1, terminal: Int32 = -1
        XCTAssertEqual(openpty(&master, &terminal, nil, nil, nil), 0)
        defer { close(master); close(terminal) }
        for environment in [[:], ["CI": ""], ["CI": "false"], ["NONINTERACTIVE": "0"], ["DEBIAN_FRONTEND": "dialog"]] { XCTAssertNil(promptRefusal(input: terminal, environment)) }
        for (name, value) in [("CI", "true"), ("CI", "woodpecker"), ("NONINTERACTIVE", "1"), ("DEBIAN_FRONTEND", "noninteractive")] {
            XCTAssertTrue(try XCTUnwrap(promptRefusal(input: terminal, [name: value])).hasPrefix(name))
        }
        let pipe = Pipe()
        XCTAssertTrue(try XCTUnwrap(promptRefusal(input: pipe.fileHandleForReading.fileDescriptor, [:])).contains("no terminal"))
        setenv("CI", "true", 1); defer { unsetenv("CI") }
        XCTAssertThrowsError(try promptForChoice(["a", "b"], question: "Which?", input: terminal)) { XCTAssertEqual("\($0)", "CI is set, so herd asks nothing. Pass the answer to \"Which?\" in the command. Choices: a, b") }
        XCTAssertThrowsError(try readSetupPassword(input: terminal)) { XCTAssertTrue("\($0)".contains("CI is set")) }
    }

    func testTerminalColorsStayOutOfRedirectedOutput() {
        let output = Pipe()
        XCTAssertEqual(terminalColor("Restart command", 36, fd: output.fileHandleForWriting.fileDescriptor), "Restart command")
    }

    func testSetupPromptsWithoutEchoAndAllowsSkipping() throws {
        for (password, mode) in [("synthetic account password", O_RDWR), ("", O_RDWR), ("synthetic account password", O_RDONLY)] {
            var masterFD: Int32 = -1, terminalFD: Int32 = -1
            XCTAssertEqual(openpty(&masterFD, &terminalFD, nil, nil, nil), 0)
            let master = masterFD, terminal = terminalFD
            defer { close(master); close(terminal) }
            let input = open(try XCTUnwrap(ttyname(terminal)), mode | O_NOCTTY)
            XCTAssertGreaterThanOrEqual(input, 0)
            defer { close(input) }
            let answered = expectation(description: "Answer setup prompt")
            defer { wait(for: [answered], timeout: 3) }
            DispatchQueue.global().async {
                defer { answered.fulfill() }
                // The terminal passes the prompt on in pieces, so one read can return only its start.
                var prompt = Data()
                while !String(decoding: prompt, as: UTF8.self).contains("Enter to cancel") {
                    var ready = pollfd(fd: master, events: Int16(POLLIN), revents: 0), piece = [UInt8](repeating: 0, count: 256)
                    let readyCount = poll(&ready, 1, 2000)
                    XCTAssertEqual(readyCount, 1)
                    guard readyCount == 1 else { return }
                    let count = read(master, &piece, piece.count)
                    XCTAssertGreaterThan(count, 0)
                    guard count > 0 else { return }
                    prompt.append(contentsOf: piece.prefix(count))
                }
                var flags = termios()
                XCTAssertEqual(tcgetattr(terminal, &flags), 0)
                XCTAssertEqual(flags.c_lflag & tcflag_t(ECHO | ECHONL), 0)
                let bytes = Array((password + "\n").utf8)
                XCTAssertEqual(write(master, bytes, bytes.count), bytes.count)
            }
            let value = try readSetupPassword(input: input)
            XCTAssertEqual(value, password.isEmpty ? nil : password)
        }
    }

    func testSetupPasswordInputPreservesWhitespaceAndRejectsInvalidValues() throws {
        func readInput(_ bytes: Data) throws -> String? {
            let input = Pipe()
            let written = expectation(description: "Write synthetic password")
            DispatchQueue.global().async {
                try? input.fileHandleForWriting.write(contentsOf: bytes)
                try? input.fileHandleForWriting.close()
                written.fulfill()
            }
            defer { wait(for: [written], timeout: 3) }
            return try readSetupPassword(input: input.fileHandleForReading.fileDescriptor)
        }
        XCTAssertNil(try readInput(Data()))
        XCTAssertEqual(try readInput(Data("  synthetic café\t \n".utf8)), "  synthetic café\t ")
        XCTAssertEqual(try readInput(Data(String(repeating: "a", count: 1023).utf8))?.count, 1023)
        for bytes in [Data("\n".utf8), Data("password\n\n".utf8), Data("password\r".utf8), Data("password\rTAIL".utf8),
                      Data("two\nlines".utf8), Data([0xFF]), Data("bad\0password".utf8), Data(repeating: 65, count: 1024),
                      Data(String(repeating: "é", count: 512).utf8), Data(repeating: 65, count: 16 * 1024 + 2)] {
            XCTAssertThrowsError(try readInput(bytes))
        }
    }

    func readPassword(capacity: Int = 128, answer: @escaping (Int32) -> Void) throws -> (Int32, Data) {
        var masterFD: Int32 = -1, terminalFD: Int32 = -1
        guard openpty(&masterFD, &terminalFD, nil, nil, nil) == 0 else {
            throw VitalsError("Cannot open test terminal pair")
        }
        let master = masterFD, terminal = terminalFD
        defer { close(master); close(terminal) }
        let flags = fcntl(terminal, F_GETFL)
        var original = termios()
        XCTAssertEqual(tcgetattr(terminal, &original), 0)
        original.c_lflag |= tcflag_t(ECHO | ECHONL)
        XCTAssertEqual(tcsetattr(terminal, TCSANOW, &original), 0)
        let answered = expectation(description: "Answer hidden prompt")
        DispatchQueue.global().async {
            var ready = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            XCTAssertEqual(poll(&ready, 1, 2000), 1)
            var prompt = [UInt8](repeating: 0, count: 128)
            if ready.revents & Int16(POLLIN) != 0 {
                XCTAssertGreaterThan(read(master, &prompt, prompt.count), 0)
            }
            var hidden = termios()
            XCTAssertEqual(tcgetattr(terminal, &hidden), 0)
            XCTAssertEqual(hidden.c_lflag & tcflag_t(ECHO | ECHONL), 0)
            XCTAssertNotEqual(fcntl(terminal, F_GETFL) & O_NONBLOCK, 0)
            answer(master)
            answered.fulfill()
        }
        var output = [UInt8](repeating: 42, count: capacity)
        var count = 0
        let status = mv_read_password(terminal, "Password: ", &output, capacity, &count)
        wait(for: [answered], timeout: 3)
        var restored = termios()
        XCTAssertEqual(tcgetattr(terminal, &restored), 0)
        XCTAssertEqual(restored.c_lflag, original.c_lflag)
        XCTAssertEqual(fcntl(terminal, F_GETFL) & O_NONBLOCK, flags & O_NONBLOCK)
        if status != 0 {
            XCTAssertEqual(count, 0)
            XCTAssertTrue(output.allSatisfy { $0 == 0 })
        }
        return (status, Data(output.prefix(count)))
    }

    func testPasswordIsHiddenAndTerminalEchoIsRestored() throws {
        let password = " &<synthetic café> "
        let (status, value) = try readPassword { master in
            let input = Array((password + "\n").utf8)
            XCTAssertEqual(write(master, input, input.count), input.count)
        }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(String(decoding: value, as: UTF8.self), password)
    }

    func testOverflowClearsInputAndRestoresEcho() throws {
        let (status, _) = try readPassword(capacity: 4) { master in
            let input = Array("longer\n".utf8)
            XCTAssertEqual(write(master, input, input.count), input.count)
        }
        XCTAssertEqual(status, EOVERFLOW)
    }

    func testEndOfInputCancelsWithoutKeepingPasswordBytes() throws {
        let (status, _) = try readPassword { master in
            var eof: UInt8 = 4
            XCTAssertEqual(write(master, &eof, 1), 1)
        }
        XCTAssertEqual(status, ECANCELED)
    }

    func testInterruptRestoresEchoBeforeForwardingSignal() throws {
        let previous = signal(SIGINT, SIG_IGN)
        defer { _ = signal(SIGINT, previous) }
        let (status, _) = try readPassword { _ in
            XCTAssertEqual(kill(getpid(), SIGINT), 0)
        }
        XCTAssertEqual(status, EINTR)
    }

    func testPipeInputIsRejected() {
        let pipe = Pipe()
        var output = [UInt8](repeating: 42, count: 16)
        var count = 0
        XCTAssertEqual(mv_read_password(pipe.fileHandleForReading.fileDescriptor, "Password: ", &output, output.count, &count), ENOTTY)
        XCTAssertEqual(count, 0)
        XCTAssertTrue(output.allSatisfy { $0 == 0 })
    }
}
