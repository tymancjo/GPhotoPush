import Foundation

/// Where photos go.
enum Destination: String, Codable, CaseIterable, Identifiable, Sendable {
    case google, apple
    var id: String { rawValue }
    var title: String { self == .google ? "Google Photos" : "Apple Photos" }
    var short: String { self == .google ? "Google" : "Apple" }
    var symbol: String { self == .google ? "cloud" : "photo.on.rectangle.angled" }
}

/// One local folder (with all its subfolders) that uploads into one album.
struct SourceFolder: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var album: String
    var path: String
    var enabled: Bool = true
    var google: Bool = true
    var apple: Bool = false

    init(album: String, path: String) {
        self.album = album
        self.path = path
    }

    // Tolerant decoding so configs from older versions keep working.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id      = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        album   = try c.decode(String.self, forKey: .album)
        path    = try c.decode(String.self, forKey: .path)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        google  = try c.decodeIfPresent(Bool.self, forKey: .google) ?? true
        apple   = try c.decodeIfPresent(Bool.self, forKey: .apple) ?? false
    }

    func sends(to d: Destination) -> Bool { enabled && (d == .google ? google : apple) }

    var url: URL { URL(fileURLWithPath: path) }
    var exists: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

struct AppSettings: Codable, Sendable {
    var sources: [SourceFolder] = []
    var rclonePath: String = AppSettings.detectRclone()
    var remote: String = "gphotos"
    var libraryOnly: Bool = false
    var appleFolder: String = "GPhotos Push"   // folder in Apple Photos that holds the albums ("" = top level)
    var limitDays: Bool = false
    var days: Int = 30
    var autoDaily: Bool = false
    var autoHour: Int = 3
    var lastAutoRun: Date?
    var lastRun: Date?
    var lastSummary: String = ""

    init() {}

    // Tolerant decoding: missing keys fall back to defaults, so old config files keep working.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        sources     = try c.decodeIfPresent([SourceFolder].self, forKey: .sources) ?? d.sources
        rclonePath  = try c.decodeIfPresent(String.self, forKey: .rclonePath) ?? d.rclonePath
        remote      = try c.decodeIfPresent(String.self, forKey: .remote) ?? d.remote
        libraryOnly = try c.decodeIfPresent(Bool.self, forKey: .libraryOnly) ?? d.libraryOnly
        appleFolder = try c.decodeIfPresent(String.self, forKey: .appleFolder) ?? d.appleFolder
        limitDays   = try c.decodeIfPresent(Bool.self, forKey: .limitDays) ?? d.limitDays
        days        = try c.decodeIfPresent(Int.self, forKey: .days) ?? d.days
        autoDaily   = try c.decodeIfPresent(Bool.self, forKey: .autoDaily) ?? d.autoDaily
        autoHour    = try c.decodeIfPresent(Int.self, forKey: .autoHour) ?? d.autoHour
        lastAutoRun = try c.decodeIfPresent(Date.self, forKey: .lastAutoRun)
        lastRun     = try c.decodeIfPresent(Date.self, forKey: .lastRun)
        lastSummary = try c.decodeIfPresent(String.self, forKey: .lastSummary) ?? d.lastSummary
    }

    func uses(_ d: Destination) -> Bool { sources.contains { $0.sends(to: d) } }

    static func detectRclone() -> String {
        for p in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/usr/bin/rclone"]
        where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return "/opt/homebrew/bin/rclone"
    }
}

/// Files live in ~/.gphotos_push — the Google list is shared with the Python script.
enum Paths {
    static let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gphotos_push")
    static let config = base.appendingPathComponent("config.json")
    static let log = base.appendingPathComponent("app.log")

    static func state(_ d: Destination) -> URL {
        base.appendingPathComponent(d == .google ? "uploaded.tsv" : "uploaded_apple.tsv")
    }

    static func ensureBase() {
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
}

struct PendingCount: Equatable, Sendable {
    var google = 0
    var apple = 0
}

struct LogLine: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
}
