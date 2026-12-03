import Foundation

/// A file that still needs uploading.
struct Candidate: Sendable {
    let dir: URL
    let name: String
    let rel: String
    let size: Int64
}

struct ScanResult: Sendable {
    var found: [Candidate] = []
    var dataless: [Candidate] = []   // iCloud placeholders, not downloaded on this Mac yet
}

struct RunSummary: Sendable {
    var uploaded = 0
    var failed = 0
    var waitingICloud = 0
    var cancelled = false
}

/// Holds the running rclone process so the UI can stop it.
final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var _cancelled = false

    var cancelled: Bool { lock.withLock { _cancelled } }
    func set(_ p: Process?) { lock.withLock { process = p } }
    func reset() { lock.withLock { _cancelled = false; process = nil } }
    func cancel() {
        lock.withLock {
            _cancelled = true
            if let p = process, p.isRunning { p.terminate() }
        }
    }
}

/// Splits streamed process output into lines.
private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private let emit: @Sendable (String) -> Void
    init(_ emit: @escaping @Sendable (String) -> Void) { self.emit = emit }

    func append(_ data: Data) {
        var lines: [String] = []
        lock.withLock {
            pending.append(data)
            while let nl = pending.firstIndex(of: 0x0A) {
                let lineData = pending[pending.startIndex..<nl]
                pending.removeSubrange(pending.startIndex...nl)
                if let s = String(data: lineData, encoding: .utf8) { lines.append(s) }
            }
        }
        for l in lines where !l.trimmingCharacters(in: .whitespaces).isEmpty { emit(l) }
    }

    func flush() {
        var rest = ""
        lock.withLock {
            rest = String(data: pending, encoding: .utf8) ?? ""
            pending.removeAll()
        }
        if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { emit(rest) }
    }
}

enum UploadEngine {
    static let extensions: Set<String> = ["jpg", "jpeg"]
    private static let sfDataless: UInt32 = 0x4000_0000

    // MARK: state file (album \t relative path \t size) — same format as gphotos_push.py

    static func stateKey(_ album: String, _ rel: String, _ size: Int64) -> String {
        "\(album)\t\(rel)\t\(size)"
    }

    static func loadState() -> Set<String> {
        guard let text = try? String(contentsOf: Paths.state, encoding: .utf8) else { return [] }
        var set = Set<String>()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 3 { set.insert("\(parts[0])\t\(parts[1])\t\(parts[2])") }
        }
        return set
    }

    static func appendState(album: String, items: [Candidate]) {
        guard !items.isEmpty else { return }
        Paths.ensureBase()
        let text = items.map { stateKey(album, $0.rel, $0.size) + "\n" }.joined()
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: Paths.state) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: Paths.state)
        }
    }

    // MARK: scanning

    /// Walks a source folder recursively and returns JPGs not yet in the state file.
    /// - newerThan: only files whose newest of (modified, created) is after this date
    /// - olderThan: only files modified before this date (used for the baseline)
    static func scan(_ source: SourceFolder, done: Set<String>,
                     newerThan: Date? = nil, olderThan: Date? = nil) -> ScanResult {
        var result = ScanResult()
        let root = source.url.standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard let en = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return result }

        for case let url as URL in en {
            guard extensions.contains(url.pathExtension.lowercased()) else { continue }
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & 0o170000) == 0o100000 /* regular file */ else { continue }

            let full = url.standardizedFileURL.path
            let rel = full.hasPrefix(rootPath) ? String(full.dropFirst(rootPath.count)) : url.lastPathComponent
            let size = Int64(st.st_size)
            if done.contains(stateKey(source.album, rel, size)) { continue }

            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            let birth = Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec))
            if let n = newerThan, max(mtime, birth) < n { continue }
            // baseline uses modification time only: iCloud may reset creation time when syncing
            if let o = olderThan, mtime >= o { continue }

            let c = Candidate(dir: url.deletingLastPathComponent(), name: url.lastPathComponent, rel: rel, size: size)
            if st.st_flags & sfDataless != 0 { result.dataless.append(c) } else { result.found.append(c) }
        }
        return result
    }

    // MARK: rclone

    /// Runs a command, streaming its output line by line. Returns the exit code.
    @discardableResult
    static func runProcess(_ path: String, _ args: [String], box: ProcessBox?,
                           log: @escaping @Sendable (String) -> Void) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let buffer = LineBuffer(log)
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { buffer.append(d) }
        }
        do {
            try p.run()
        } catch {
            reader.readabilityHandler = nil
            log("✖ Could not start \(path): \(error.localizedDescription)")
            return -1
        }
        box?.set(p)
        p.waitUntilExit()
        reader.readabilityHandler = nil
        buffer.append(reader.readDataToEndOfFile())
        buffer.flush()
        box?.set(nil)
        return p.terminationStatus
    }

    static func destination(_ s: AppSettings, album: String) -> String {
        s.libraryOnly ? "\(s.remote):upload" : "\(s.remote):album/\(album)"
    }

    /// Uploads files from one directory into the destination in a single rclone call.
    static func uploadGroup(dir: URL, names: [String], dest: String, settings: AppSettings,
                            dryRun: Bool, box: ProcessBox,
                            log: @escaping @Sendable (String) -> Void) -> Bool {
        let listURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gphotos-\(UUID().uuidString).txt")
        do {
            try (names.joined(separator: "\n") + "\n").write(to: listURL, atomically: true, encoding: .utf8)
        } catch {
            log("✖ Could not write file list: \(error.localizedDescription)")
            return false
        }
        defer { try? FileManager.default.removeItem(at: listURL) }

        var args = ["copy", dir.path, dest,
                    "--files-from-raw", listURL.path,
                    "--no-check-dest",            // Google Photos can't compare size/time; we keep our own state
                    "--transfers", "4",
                    "--retries", "3",
                    "--low-level-retries", "10",
                    "-v", "--stats-one-line", "--stats", "15s"]
        if dryRun { args.append("--dry-run") }
        return runProcess(settings.rclonePath, args, box: box, log: log) == 0
    }

    // MARK: whole run

    static func run(settings: AppSettings, dryRun: Bool, box: ProcessBox,
                    log: @escaping @Sendable (String) -> Void) -> RunSummary {
        var summary = RunSummary()
        let done = loadState()
        let newer: Date? = settings.limitDays
            ? Date().addingTimeInterval(-Double(settings.days) * 86_400) : nil
        var dataless: [Candidate] = []

        for source in settings.sources where source.enabled {
            if box.cancelled { summary.cancelled = true; break }
            guard source.exists else { log("⚠︎ \(source.album): folder not found – \(source.path)"); continue }

            let scan = scan(source, done: done, newerThan: newer)
            dataless += scan.dataless
            if scan.found.isEmpty { log("\(source.album): nothing new"); continue }
            log("\(source.album): \(scan.found.count) new file(s)")

            let dest = destination(settings, album: source.album)
            let groups = Dictionary(grouping: scan.found, by: { $0.dir })
            for dir in groups.keys.sorted(by: { $0.path < $1.path }) {
                if box.cancelled { summary.cancelled = true; break }
                let items = groups[dir]!
                let relDir = items[0].rel.contains("/") ? (items[0].rel as NSString).deletingLastPathComponent : "."
                log("  ↑ \(relDir) – \(items.count) file(s)")
                let ok = uploadGroup(dir: dir, names: items.map(\.name), dest: dest,
                                     settings: settings, dryRun: dryRun, box: box, log: log)
                if ok {
                    if !dryRun { appendState(album: source.album, items: items) }
                    summary.uploaded += items.count
                } else if box.cancelled {
                    summary.cancelled = true
                } else {
                    log("  ✖ upload failed for \(relDir) – will retry next run")
                    summary.failed += items.count
                }
            }
        }

        summary.waitingICloud = dataless.count
        if !dataless.isEmpty && !summary.cancelled {
            log("☁︎ \(dataless.count) file(s) are only in iCloud – asking macOS to download them; they'll upload next run.")
            if !dryRun {
                for c in dataless {
                    runProcess("/usr/bin/brctl", ["download", c.dir.appendingPathComponent(c.name).path],
                               box: nil, log: { _ in })
                }
            }
        }
        return summary
    }

    /// Records every file modified before `date` as already uploaded (no upload).
    static func markDone(before date: Date, settings: AppSettings,
                         log: @escaping @Sendable (String) -> Void) -> Int {
        let done = loadState()
        var total = 0
        for source in settings.sources where source.enabled && source.exists {
            let r = scan(source, done: done, olderThan: date)
            let items = r.found + r.dataless
            appendState(album: source.album, items: items)
            log("\(source.album): \(items.count) file(s) marked as already uploaded")
            total += items.count
        }
        return total
    }

    /// Counts pending files per source (for the UI).
    static func pendingCounts(settings: AppSettings) -> [UUID: Int] {
        let done = loadState()
        let newer: Date? = settings.limitDays
            ? Date().addingTimeInterval(-Double(settings.days) * 86_400) : nil
        var out: [UUID: Int] = [:]
        for s in settings.sources where s.exists {
            let r = scan(s, done: done, newerThan: newer)
            out[s.id] = r.found.count + r.dataless.count
        }
        return out
    }
}
