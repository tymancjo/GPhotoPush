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
    var google = 0
    var apple = 0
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

    static func loadState(_ d: Destination) -> Set<String> {
        guard let text = try? String(contentsOf: Paths.state(d), encoding: .utf8) else { return [] }
        var set = Set<String>()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 3 { set.insert("\(parts[0])\t\(parts[1])\t\(parts[2])") }
        }
        return set
    }

    static func appendState(_ d: Destination, album: String, items: [Candidate]) {
        guard !items.isEmpty else { return }
        Paths.ensureBase()
        let url = Paths.state(d)
        let text = items.map { stateKey(album, $0.rel, $0.size) + "\n" }.joined()
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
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

    static func cutoff(_ s: AppSettings) -> Date? {
        s.limitDays ? Date().addingTimeInterval(-Double(s.days) * 86_400) : nil
    }

    static func run(settings: AppSettings, dryRun: Bool, box: ProcessBox,
                    log: @escaping @Sendable (String) -> Void) -> RunSummary {
        var summary = RunSummary()
        var dataless: [String: Candidate] = [:]

        // Apple first: it's local and fast.
        if settings.uses(.apple) && !box.cancelled {
            if ApplePhotos.authorized {
                runApple(settings: settings, dryRun: dryRun, box: box, summary: &summary,
                         dataless: &dataless, log: log)
            } else {
                log("✖ [Apple] No access to Photos (\(ApplePhotos.statusText)). Allow it in the Apple Photos section.")
            }
        }

        if settings.uses(.google) && !box.cancelled {
            if FileManager.default.isExecutableFile(atPath: settings.rclonePath) {
                runGoogle(settings: settings, dryRun: dryRun, box: box, summary: &summary,
                          dataless: &dataless, log: log)
            } else {
                log("✖ [Google] rclone not found at \(settings.rclonePath) – brew install rclone")
            }
        }
        if box.cancelled { summary.cancelled = true }

        summary.waitingICloud = dataless.count
        if !dataless.isEmpty && !summary.cancelled {
            log("☁︎ \(dataless.count) file(s) are only in iCloud – asking macOS to download them; they'll go up next run.")
            if !dryRun {
                for path in dataless.keys {
                    runProcess("/usr/bin/brctl", ["download", path], box: nil, log: { _ in })
                }
            }
        }
        return summary
    }

    private static func runGoogle(settings: AppSettings, dryRun: Bool, box: ProcessBox,
                                  summary: inout RunSummary, dataless: inout [String: Candidate],
                                  log: @escaping @Sendable (String) -> Void) {
        let done = loadState(.google)
        for source in settings.sources where source.sends(to: .google) {
            if box.cancelled { return }
            guard source.exists else { log("⚠︎ [Google] \(source.album): folder not found – \(source.path)"); continue }

            let scan = scan(source, done: done, newerThan: cutoff(settings))
            for c in scan.dataless { dataless[c.dir.appendingPathComponent(c.name).path] = c }
            if scan.found.isEmpty { log("[Google] \(source.album): nothing new"); continue }
            log("[Google] \(source.album): \(scan.found.count) new file(s)")

            let dest = destination(settings, album: source.album)
            let groups = Dictionary(grouping: scan.found, by: { $0.dir })
            for dir in groups.keys.sorted(by: { $0.path < $1.path }) {
                if box.cancelled { return }
                let items = groups[dir]!
                let relDir = items[0].rel.contains("/") ? (items[0].rel as NSString).deletingLastPathComponent : "."
                log("  ↑ \(relDir) – \(items.count) file(s)")
                let ok = uploadGroup(dir: dir, names: items.map(\.name), dest: dest,
                                     settings: settings, dryRun: dryRun, box: box, log: log)
                if ok {
                    if !dryRun { appendState(.google, album: source.album, items: items) }
                    summary.google += items.count
                } else if !box.cancelled {
                    log("  ✖ [Google] upload failed for \(relDir) – will retry next run")
                    summary.failed += items.count
                }
            }
        }
    }

    private static func runApple(settings: AppSettings, dryRun: Bool, box: ProcessBox,
                                 summary: inout RunSummary, dataless: inout [String: Candidate],
                                 log: @escaping @Sendable (String) -> Void) {
        let done = loadState(.apple)
        for source in settings.sources where source.sends(to: .apple) {
            if box.cancelled { return }
            guard source.exists else { log("⚠︎ [Apple] \(source.album): folder not found – \(source.path)"); continue }

            let scan = scan(source, done: done, newerThan: cutoff(settings))
            for c in scan.dataless { dataless[c.dir.appendingPathComponent(c.name).path] = c }
            if scan.found.isEmpty { log("[Apple] \(source.album): nothing new"); continue }
            log("[Apple] \(source.album): \(scan.found.count) new file(s)")

            if dryRun {
                for c in scan.found.prefix(200) { log("  + \(c.rel)") }
                if scan.found.count > 200 { log("  … and \(scan.found.count - 200) more") }
                summary.apple += scan.found.count
                continue
            }

            guard let album = ApplePhotos.findOrCreateAlbum(source.album, folder: settings.appleFolder, log: log) else {
                summary.failed += scan.found.count
                continue
            }

            let files = scan.found.sorted { $0.rel < $1.rel }
            var progress = 0
            for start in stride(from: 0, to: files.count, by: ApplePhotos.batchSize) {
                if box.cancelled { return }
                let batch = Array(files[start..<min(start + ApplePhotos.batchSize, files.count)])
                let results = ApplePhotos.importFiles(batch, album: album, log: log)
                let added = zip(batch, results).filter { $0.1 }.map { $0.0 }
                appendState(.apple, album: source.album, items: added)
                summary.apple += added.count
                summary.failed += batch.count - added.count
                progress += batch.count
                log("  ↑ \(source.album): \(progress)/\(files.count)")
            }
        }
    }

    /// Records every file modified before `date` as already sent to the given destinations (no upload).
    static func markDone(before date: Date, destinations: [Destination], settings: AppSettings,
                         log: @escaping @Sendable (String) -> Void) -> Int {
        var total = 0
        for d in destinations {
            let done = loadState(d)
            for source in settings.sources where source.sends(to: d) && source.exists {
                let r = scan(source, done: done, olderThan: date)
                let items = r.found + r.dataless
                appendState(d, album: source.album, items: items)
                log("[\(d.short)] \(source.album): \(items.count) file(s) marked as already uploaded")
                total += items.count
            }
        }
        return total
    }

    /// Counts pending files per source and destination (for the UI).
    static func pendingCounts(settings: AppSettings) -> [UUID: PendingCount] {
        let doneG = loadState(.google)
        let doneA = loadState(.apple)
        let newer = cutoff(settings)
        var out: [UUID: PendingCount] = [:]
        for s in settings.sources where s.exists {
            var p = PendingCount()
            if s.google {
                let r = scan(s, done: doneG, newerThan: newer)
                p.google = r.found.count + r.dataless.count
            }
            if s.apple {
                let r = scan(s, done: doneA, newerThan: newer)
                p.apple = r.found.count + r.dataless.count
            }
            out[s.id] = p
        }
        return out
    }
}
