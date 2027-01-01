import XCTest
@testable import HerdOfMacsCore

final class AppBundleTests: TemporaryTest {
    private var app: URL { directory.appendingPathComponent("Applications/HerdOfMacs.app") }
    private var program: URL { app.appendingPathComponent("Contents/Helpers/herd") }
    private var localBin: URL { directory.appendingPathComponent(".local/bin") }
    private var brewBin: URL { directory.appendingPathComponent("homebrew/bin") }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        let resources = app.appendingPathComponent("Contents/Resources")
        for folder in [resources, program.deletingLastPathComponent(), localBin, brewBin] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for name in ["config.example.yaml", "topgrade.toml", "launchd"] {
            try fm.copyItem(at: repository.appendingPathComponent(name), to: resources.appendingPathComponent(name))
        }
        try fm.copyItem(at: repository.appendingPathComponent(".build/debug/herd"), to: program)
        try setVersion("1.0.0")
        paths = try Paths(environment: ["HOME": directory.path], repository: resources)
    }
    private func setVersion(_ version: String) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
    }
    private func link(_ link: URL, to destination: URL) throws { try fm.createSymbolicLink(at: link, withDestinationURL: destination) }
    private func target(_ name: String) -> String? { try? fm.destinationOfSymbolicLink(atPath: localBin.appendingPathComponent(name).path) }
    private func install() throws {
        var installer = Installer(paths: paths, settings: try Settings.parse("telegram: {enabled: false}"), runner: RecordingRunner(),
                                  validatePlatform: {}, checkCredentials: { _, _ in })
        installer.homebrewBin = brewBin
        try installer.run()
    }

    func testLinkedCommandUsesTheAppEvenWhenACheckoutIsNamed() throws {
        try link(brewBin.appendingPathComponent("herdofmacs"), to: program)
        try fm.removeItem(at: app.appendingPathComponent("Contents/Resources/config.example.yaml"))
        try atomicWrite("machine_name: From the app\n", to: app.appendingPathComponent("Contents/Resources/config.example.yaml"))
        let result = try ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path]).run(
            Invocation(executable: brewBin.appendingPathComponent("herdofmacs").path, arguments: ["check", "config", "--repair"], directory: directory, timeout: 5))
        XCTAssertTrue(result.succeeded, result.output)
        XCTAssertEqual(readText(directory.appendingPathComponent(".config/herdofmacs/config.yaml")), "machine_name: From the app\n")
    }
    func testAnUnpackedArchiveUsesItsOwnFiles() throws {
        let root = directory.appendingPathComponent("local")
        for folder in ["bin", "lib/herdofmacs"] { try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true) }
        try fm.copyItem(at: repository.appendingPathComponent(".build/debug/herd"), to: root.appendingPathComponent("bin/herd"))
        try atomicWrite("machine_name: From the archive\n", to: root.appendingPathComponent("lib/herdofmacs/config.example.yaml"))
        let result = try ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path]).run(
            Invocation(executable: root.appendingPathComponent("bin/herd").path, arguments: ["check", "config", "--repair"], directory: directory, timeout: 5))
        XCTAssertTrue(result.succeeded, result.output)
        XCTAssertEqual(readText(directory.appendingPathComponent(".config/herdofmacs/config.yaml")), "machine_name: From the archive\n")
    }
    func testJobsRunTheProgramInsideTheAppAndHomebrewOwnsTheCommand() throws {
        try link(brewBin.appendingPathComponent("herd"), to: program)
        try link(localBin.appendingPathComponent("herd"), to: repository.appendingPathComponent("bin/herd"))
        try link(localBin.appendingPathComponent("herd-bot"), to: repository.appendingPathComponent("bin/herd"))
        try link(localBin.appendingPathComponent("apple-temps"), to: URL(fileURLWithPath: "/somewhere/else"))
        try install()
        XCTAssertNil(target("herd"))
        XCTAssertNil(target("herd-bot"))
        XCTAssertEqual(target("apple-temps"), "/somewhere/else")
        let data = try Data(contentsOf: directory.appendingPathComponent("Library/LaunchAgents/com.herdofmacs.update.plist"))
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["ProgramArguments"] as? [String], [program.path, "run", "update"])
        XCTAssertEqual(plist["AssociatedBundleIdentifiers"] as? String, "com.herdofmacs.app")
    }
    func testAppWithoutHomebrewLinksTheCommandItself() throws {
        try install()
        XCTAssertEqual(target("herd"), program.path)
    }
    func testUpdateRestartsJobsOnlyWhenTheAppChanged() async throws {
        let settings = try Settings.parse("{telegram: {enabled: false}, update: {self_update: true}}")
        for updated in [false, true] {
            let runner = RecordingRunner()
            runner.respond = { call in
                if call.executable == "topgrade", updated { try self.setVersion("1.1.0") }
                return ProcessResult(status: 0, output: call.arguments == ["version"] ? "herd 1.1.0" : "")
            }
            _ = try await Updater(paths: paths, settings: settings, runner: runner, messenger: RecordingMessenger(), settle: 0).run()
            let installs = runner.calls.filter { $0.executable == program.path && $0.arguments.first == "install" }.map(\.arguments)
            XCTAssertEqual(installs, updated ? [["install", "--from-update"]] : [])
            XCTAssertFalse(runner.calls.contains { $0.executable == "git" })
        }
    }
    func testUpdateAndRestartWaitsForARunningUpdateThenReinstalls() async throws {
        let runner = RecordingRunner()
        runner.respond = { call in
            if call.arguments.first == "upgrade" { try self.setVersion("1.1.0") }
            return ProcessResult(status: 0, output: call.arguments == ["version"] ? "herd 1.1.0" : "")
        }
        var lock: JobLock? = try JobLock(paths.data.appendingPathComponent("update.lock"))
        let updater = Updater(paths: paths, settings: try Settings.parse("telegram: {enabled: false}"), runner: runner, messenger: RecordingMessenger(), settle: 0)
        let update = Task { try await updater.updateApp(poll: 0.05) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(runner.calls.isEmpty)
        withExtendedLifetime(lock) {}
        lock = nil
        let result = try await update.value
        XCTAssertEqual(result, "herdofmacs: now 1.1.0, reinstalled")
        XCTAssertEqual(runner.calls.filter { !["launchctl", "/usr/bin/xattr"].contains($0.executable) }.map(\.arguments),
                       [["update"], ["upgrade", "--cask", "herdofmacs"], ["version"], ["install", "--from-update"]])
        let unchanged = try await updater.updateApp()
        XCTAssertTrue(unchanged.contains("no newer version"))
    }
    func testUpdateRecordsAppManagementForStatus() async throws {
        let management = AppManagement(paths: paths, runner: RecordingRunner())
        XCTAssertNil(management.status())
        for (answer, expected) in [("granted\n", "🟢 On"), ("denied\n", "🟠 Off")] {
            let runner = RecordingRunner()
            runner.respond = { ProcessResult(status: 0, output: $0.arguments.contains("--probe") ? answer : "") }
            _ = try await Updater(paths: paths, settings: try Settings.parse("{}"), runner: runner, messenger: RecordingMessenger()).run()
            let probe = try XCTUnwrap(runner.calls.first { $0.arguments.contains("--probe") })
            XCTAssertEqual(probe.arguments, ["check", "permissions", "--probe"])
            XCTAssertTrue(probe.disclaim)
            XCTAssertTrue(try XCTUnwrap(management.status()).hasPrefix(expected))
        }
    }
    func testUpdateIsSkippedWithoutAppManagement() async throws {
        // The app's own access is off. `session` is the access of whatever started the update, such as SSH.
        for (session, dryRun, skipped) in [("denied", false, true), ("granted", false, false), ("denied", true, false)] {
            let runner = RecordingRunner(), messenger = RecordingMessenger()
            runner.respond = { ProcessResult(status: 0, output: $0.arguments.contains("--probe") ? ($0.disclaim ? "denied" : session) : "") }
            let status = try await Updater(paths: paths, settings: try Settings.parse("{}"), runner: runner, messenger: messenger).run(dryRun: dryRun)
            XCTAssertEqual(runner.calls.contains { $0.executable == "topgrade" }, !skipped)
            let message = try XCTUnwrap(messenger.messages.first)
            XCTAssertEqual(messenger.messages.count, skipped ? 1 : 2)
            XCTAssertEqual(message.contains("Update skipped"), skipped)
            guard skipped else { continue }
            XCTAssertEqual(status, 1)
            XCTAssertTrue(message.contains("herd check permissions") && message.contains("SSH"))
            let row = try XCTUnwrap(try Database(paths.database).query("SELECT status, finished_at, log_path FROM update_runs ORDER BY id DESC LIMIT 1").first)
            XCTAssertEqual(row["status"]?.string, "SKIPPED")
            XCTAssertNotNil(row["finished_at"]?.string)
            XCTAssertTrue(readText(URL(fileURLWithPath: try XCTUnwrap(row["log_path"]?.string))).contains("App Management is off"))
        }
    }
    func testMissingAccessOpensSettingsAndACheckoutHasNone() throws {
        let runner = RecordingRunner()
        runner.respond = { ProcessResult(status: 0, output: $0.arguments.contains("--probe") ? "denied" : "") }
        XCTAssertEqual(try AppManagement(paths: paths, runner: runner).request().access, .denied)
        XCTAssertEqual(runner.calls.last?.executable, "open")
        let checkout = try Paths(environment: ["HOME": directory.path], repository: repository)
        XCTAssertThrowsError(try AppManagement(paths: checkout, runner: runner).check())
    }
    func testProbeLeavesNoFileBehind() throws {
        let applications = directory.appendingPathComponent("Probe"), other = applications.appendingPathComponent("Other.app")
        try fm.createDirectory(at: applications, withIntermediateDirectories: true)
        XCTAssertEqual(AppManagement.probe(applications), .unknown)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        XCTAssertEqual(AppManagement.probe(applications), .granted)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: other.path), [])
        #if os(macOS)
        // An immutable folder fails with EPERM, as macOS does without App Management.
        try fm.setAttributes([.immutable: true], ofItemAtPath: other.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: other.path) }
        XCTAssertEqual(AppManagement.probe(applications), .denied)
        #endif
    }
    #if os(macOS)
    func testDisclaimedChildIsResponsibleForItself() throws {
        try inOwner { responsible in
            let child = try startChild(disclaim: true)
            XCTAssertEqual(responsible(child), child)
        }
    }
    func testChildInheritsTheResponsibleProcess() throws {
        try inOwner { responsible in
            let child = try startChild(disclaim: false)
            XCTAssertEqual(responsible(child), getpid())
        }
    }
    /// Runs the calling test again in a disclaimed process, which its children inherit from.
    /// Elsewhere there may be nothing to inherit: under some tmux servers, every process is
    /// responsible for itself.
    private func inOwner(test: String = #function, _ check: ((pid_t) -> pid_t) throws -> Void) throws {
        var environment = ProcessInfo.processInfo.environment
        guard environment["HERDOFMACS_TEST_OWNER"] != nil else {
            environment["HERDOFMACS_TEST_OWNER"] = "1"
            let result = try ProcessRunner(environment: environment).run(Invocation(
                executable: try XCTUnwrap(Bundle.main.executablePath),
                arguments: ["-XCTest", "HerdOfMacsCoreTests.AppBundleTests/" + test.dropLast(2), Bundle(for: Self.self).bundlePath], disclaim: true))
            XCTAssertTrue(result.succeeded && result.output.contains("Executed 1 test, with 0 failures"), result.output)
            return
        }
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        let symbol = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid"))
        let responsible = unsafeBitCast(symbol, to: Responsible.self)
        XCTAssertEqual(responsible(getpid()), getpid())
        try check { responsible($0) }
    }
    /// The process ID of a child that runs for another second.
    private func startChild(disclaim: Bool) throws -> pid_t {
        let file = directory.appendingPathComponent("pid")
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = try? ProcessRunner().run(Invocation(executable: "/bin/sh", arguments: ["-c", "echo $$ > \"$1\"; sleep 1", "sh", file.path], disclaim: disclaim))
            finished.signal()
        }
        addTeardownBlock { XCTAssertEqual(finished.wait(timeout: .now() + 5), .success) }
        var pid: pid_t = 0
        for _ in 0..<50 where pid == 0 {
            Thread.sleep(forTimeInterval: 0.02)
            pid = pid_t(readText(file).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        XCTAssertGreaterThan(pid, 0)
        return pid
    }
    #endif
}
