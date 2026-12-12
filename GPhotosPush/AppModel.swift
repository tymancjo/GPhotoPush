import Foundation
import AppKit
import ServiceManagement
import Photos

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings { didSet { save() } }
    @Published private(set) var isRunning = false
    @Published private(set) var isScanning = false
    @Published private(set) var status = "Idle"
    @Published private(set) var log: [LogLine] = []
    @Published private(set) var pending: [UUID: PendingCount] = [:]
    @Published private(set) var appleStatus: PHAuthorizationStatus = ApplePhotos.status
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled

    private let box = ProcessBox()
    private var timer: Timer?
    private let maxLogLines = 3000

    var totalPending: Int {
        settings.sources.filter(\.enabled).reduce(0) { total, s in
            let p = pending[s.id] ?? PendingCount()
            return total + (s.google ? p.google : 0) + (s.apple ? p.apple : 0)
        }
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
        NSWorkspace.shared.activateFileViewerSelecting([Paths.base])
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
        guard settings.sources.contains(where: { $0.enabled && ($0.google || $0.apple) }) else {
            appendLog("Add at least one folder first.")
            return
        }
        if settings.uses(.google) && !rcloneFound {
            appendLog("⚠︎ rclone not found at \(settings.rclonePath) – Google uploads will be skipped.")
        }
        isRunning = true
        box.reset()
        status = dryRun ? "Dry run…" : "Uploading…"
        appendLog("── \(automatic ? "Automatic" : dryRun ? "Dry" : "Manual") run started ──")
        let box = self.box
        let log = logger
        Task {
            // Ask for Photos access the first time (shows the macOS prompt).
            if settings.uses(.apple) && ApplePhotos.status == .notDetermined && !dryRun {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                appleStatus = ApplePhotos.status
            }
            let snap = settings
            let s = await Task.detached(priority: .userInitiated) {
                UploadEngine.run(settings: snap, dryRun: dryRun, box: box, log: log)
            }.value
            finish(s, dryRun: dryRun)
        }
    }

    private func finish(_ s: RunSummary, dryRun: Bool) {
        // let queued log lines land first
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                let head = dryRun ? "Would send" : "Sent"
                var parts: [String] = []
                if settings.uses(.google) { parts.append("Google \(s.google)") }
                if settings.uses(.apple) { parts.append("Apple \(s.apple)") }
                parts = [parts.isEmpty ? "Nothing to send" : "\(head): " + parts.joined(separator: ", ")]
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

    func markDone(before date: Date, destinations: [Destination]) {
        guard !isRunning else { return }
        isRunning = true
        status = "Marking older files…"
        let snap = settings
        let log = logger
        Task.detached {
            let n = UploadEngine.markDone(before: date, destinations: destinations, settings: snap, log: log)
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

    // MARK: Apple Photos access

    func requestApplePhotosAccess() {
        Task {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            appleStatus = ApplePhotos.status
            if appleStatus != .authorized { openPhotosPrivacySettings() }
        }
    }

    func refreshAppleStatus() { appleStatus = ApplePhotos.status }

    func openPhotosPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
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
