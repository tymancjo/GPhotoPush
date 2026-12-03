import Foundation

/// One local folder (with all its subfolders) that uploads into one Google Photos album.
struct SourceFolder: Identifiable, Codable, Hashable {
    var id = UUID()
    var album: String
    var path: String
    var enabled: Bool = true

    var url: URL { URL(fileURLWithPath: path) }
    var exists: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

struct AppSettings: Codable {
    var sources: [SourceFolder] = []
    var rclonePath: String = AppSettings.detectRclone()
    var remote: String = "gphotos"
    var libraryOnly: Bool = false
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
        limitDays   = try c.decodeIfPresent(Bool.self, forKey: .limitDays) ?? d.limitDays
        days        = try c.decodeIfPresent(Int.self, forKey: .days) ?? d.days
        autoDaily   = try c.decodeIfPresent(Bool.self, forKey: .autoDaily) ?? d.autoDaily
        autoHour    = try c.decodeIfPresent(Int.self, forKey: .autoHour) ?? d.autoHour
        lastAutoRun = try c.decodeIfPresent(Date.self, forKey: .lastAutoRun)
        lastRun     = try c.decodeIfPresent(Date.self, forKey: .lastRun)
        lastSummary = try c.decodeIfPresent(String.self, forKey: .lastSummary) ?? d.lastSummary
    }

    static func detectRclone() -> String {
        for p in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/usr/bin/rclone"]
        where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return "/opt/homebrew/bin/rclone"
    }
}

/// Files live in ~/.gphotos_push — the same place the Python script uses,
/// so both share one "already uploaded" list.
enum Paths {
    static let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gphotos_push")
    static let config = base.appendingPathComponent("config.json")
    static let state = base.appendingPathComponent("uploaded.tsv")
    static let log = base.appendingPathComponent("app.log")

    static func ensureBase() {
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
}

struct LogLine: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
}
