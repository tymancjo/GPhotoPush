import Foundation
import AppKit
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings { didSet { save() } }
    @Published private(set) var isRunning = false
    @Published private(set) var isScanning = false
    @Published private(set) var status = "Idle"
    @Published private(set) var log: [LogLine] = []
    @Published private(set) var pending: [UUID: Int] = [:]
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled

    private let box = ProcessBox()
    private var timer: Timer?
    private let maxLogLines = 3000

    var totalPending: Int {
        settings.sources.filter(\.enabled).reduce(0) { $0 + (pending[$1.id] ?? 0) }
    }
    var rcloneFound: Bool { FileManager.default.isExecutableFile(atPath: settings.rclonePath) }

    init() {
        Paths.ensureBase()
        if let data = try? Data(contentsOf: Paths.config),
           let s = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = s
        } else {
            settings = AppSettings()
        }
        status = settings.lastSummary.isEmpty ? "Idle" : settings.lastSummary
        startScheduler()
        refreshPending()
    }

    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(settings) { try? data.write(to: Paths.config, options: .atomic) }
    }

    // MARK: log

    func appendLog(_ text: String) {
        let line = LogLine(time: Date(), text: text)
        log.append(line)
        if log.count > maxLogLines { log.removeFirst(log.count - maxLogLines) }
        let stamp = line.time.formatted(date: .numeric, time: .standard)
        if let data = "\(stamp)  \(text)\n".data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: Paths.log) {
                _ = try? h.seekToEnd(); try? h.write(contentsOf: data); try? h.close()
            } else {
                try? data.write(to: Paths.log)
            }
        }
    }

    func clearLog() { log.removeAll() }

    /// A thread-safe logger that keeps line order (DispatchQueue.main is FIFO).
    private var logger: @Sendable (String) -> Void {
        { [weak self] text in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.appendLog(text) } }
        }
    }

    // MARK: folders

    func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose top-level photo folders. Each becomes one album; subfolders are included."
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !settings.sources.contains(where: { $0.path == url.path }) {
            settings.sources.append(SourceFolder(album: url.lastPathComponent, path: url.path))
        }
        refreshPending()
    }

    func remove(_ source: SourceFolder) {
        settings.sources.removeAll { $0.id == source.id }
        pending[source.id] = nil
    }

    func reveal(_ source: SourceFolder) {
        NSWorkspace.shared.activateFileViewerSelecting([source.url])
    }

    func revealDataFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([Paths.state.deletingLastPathComponent()])
    }

    // MARK: actions

    func refreshPending() {
        guard !isScanning else { return }
        isScanning = true
        let snap = settings
        Task.detached(priority: .utility) {
            let counts = UploadEngine.pendingCounts(settings: snap)
            await MainActor.run {
                self.pending = counts
                self.isScanning = false
            }
        }
    }

    func run(dryRun: Bool = false, automatic: Bool = false) {
        guard !isRunning else { return }
        guard rcloneFound else {
            appendLog("✖ rclone not found at \(settings.rclonePath). Install it with `brew install rclone` or set the path in Settings.")
            status = "rclone not found"
            return
        }
        guard settings.sources.contains(where: \.enabled) else {
            appendLog("Add at least one folder first.")
            return
        }
        isRunning = true
        box.reset()
        status = dryRun ? "Dry run…" : "Uploading…"
        appendLog("── \(automatic ? "Automatic" : dryRun ? "Dry" : "Manual") run started ──")
        let snap = settings
        let box = self.box
        let log = logger
        Task.detached(priority: .userInitiated) {
            let s = UploadEngine.run(settings: snap, dryRun: dryRun, box: box, log: log)
            await MainActor.run { self.finish(s, dryRun: dryRun) }
        }
    }

    private func finish(_ s: RunSummary, dryRun: Bool) {
        // let queued log lines land first
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                var parts = ["\(s.uploaded) \(dryRun ? "would upload" : "uploaded")"]
                if s.failed > 0 { parts.append("\(s.failed) failed") }
                if s.waitingICloud > 0 { parts.append("\(s.waitingICloud) waiting for iCloud") }
                let text = (s.cancelled ? "Stopped – " : "") + parts.joined(separator: ", ")
                appendLog("── \(text) ──")
                status = text
                if !dryRun {
                    settings.lastRun = Date()
                    settings.lastSummary = text
                }
                isRunning = false
                refreshPending()
            }
        }
    }

    func cancel() {
        guard isRunning else { return }
        status = "Stopping…"
        box.cancel()
    }

    func markDone(before date: Date) {
        guard !isRunning else { return }
        isRunning = true
        status = "Marking older files…"
        let snap = settings
        let log = logger
        Task.detached {
            let n = UploadEngine.markDone(before: date, settings: snap, log: log)
            await MainActor.run {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.appendLog("── \(n) file(s) marked as already uploaded ──")
                        self.status = "\(n) older files marked as uploaded"
                        self.isRunning = false
                        self.refreshPending()
                    }
                }
            }
        }
    }

    func testConnection() {
        guard rcloneFound else {
            appendLog("✖ rclone not found at \(settings.rclonePath)")
            return
        }
        let path = settings.rclonePath
        let remote = settings.remote
        let log = logger
        log("Testing \(remote): …")
        Task.detached {
            let code = UploadEngine.runProcess(path, ["lsd", "\(remote):"], box: nil, log: log)
            log(code == 0 ? "✔ Connection OK" : "✖ rclone exited with code \(code) – check `rclone config`")
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            appendLog("✖ Launch at login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: daily schedule

    private func startScheduler() {
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSchedule() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            MainActor.assumeIsolated { self?.checkSchedule() }
        }
    }

    private func checkSchedule() {
        guard settings.autoDaily, !isRunning else { return }
        let cal = Calendar.current
        let now = Date()
        guard cal.component(.hour, from: now) >= settings.autoHour else { return }
        if let last = settings.lastAutoRun, cal.isDate(last, inSameDayAs: now) { return }
        settings.lastAutoRun = now
        run(automatic: true)
    }
}
