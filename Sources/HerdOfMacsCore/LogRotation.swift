import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// The shared log and its older files. Those are in the data folder, because macOS deletes what nobody touched for three days from /tmp.
struct LogRotation {
    /// Nil when there is no data folder. Then nothing rotates either.
    static let standard = (try? Paths()).map { LogRotation(archive: $0.data) }
    var path = JobLog.file
    let archive: URL
    init(path: String = JobLog.file, archive data: URL) { self.path = path; archive = data.appendingPathComponent("logs") }

    /// Newest first: a name holds the time of the file's first line.
    var older: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("herdofmacs-") && $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    /// Moves the log away when its first line is from an earlier interval. Intervals count in UTC, like the log, so a day's file starts at 00:00 UTC.
    /// An older file goes `keep` after its last line. A move loses no line: who has the file open goes on writing to it until `follow`. `busy` puts the move off.
    func rotate(every interval: TimeInterval, keep: TimeInterval, now: Date = Date(), busy: () -> Bool = { false }) throws {
        let fm = FileManager.default
        for file in older {
            guard let written = try fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date,
                  now.timeIntervalSince(written) >= keep else { continue }
            try fm.removeItem(at: file)
        }
        guard let first = firstTime, let start = Self.date(first) else { return }
        func period(_ date: Date) -> Double { (date.timeIntervalSince1970 / interval).rounded(.down) }
        guard period(now) > period(start), !busy() else { return }
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.moveItem(atPath: path, toPath: archive.appendingPathComponent("herdofmacs-\(first.replacingOccurrences(of: ":", with: "")).jsonl").path)
    }
    /// Skips the plain text of a crash.
    private var firstTime: String? {
        guard let file = FileHandle(forReadingAtPath: path), let data = try? file.read(upToCount: 65536) else { return nil }
        return capture(#"(?m)^\{"time":"([0-9T:.-]+Z)""#, in: String(decoding: data, as: UTF8.self))
    }
    private static func date(_ text: String) -> Date? {
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.date(from: text)
    }
    /// launchd opens the log once, when a job starts. This points the job's output at the new file after a move or a deletion.
    func follow(_ descriptors: [Int32] = [STDOUT_FILENO, STDERR_FILENO]) {
        for descriptor in descriptors {
            var output = stat(), log = stat()
            guard fstat(descriptor, &output) == 0, output.st_mode & S_IFMT == S_IFREG else { continue }
            if stat(path, &log) == 0, log.st_ino == output.st_ino, log.st_dev == output.st_dev { continue }
            // Output that someone sent to another file stays there.
            guard output.st_nlink == 0 || older.contains(where: {
                var file = stat()
                return stat($0.path, &file) == 0 && file.st_ino == output.st_ino && file.st_dev == output.st_dev
            }), let new = JobLog.handle(path) else { continue }
            dup2(new.fileDescriptor, descriptor)
        }
    }
}
