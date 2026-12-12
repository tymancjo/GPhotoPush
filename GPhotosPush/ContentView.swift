import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    FoldersSection()
                    OptionsSection()
                    RcloneSection()
                    ApplePhotosSection()
                    BaselineSection()
                }
                .padding(20)
            }
            .frame(minWidth: 520, idealWidth: 600)

            LogPanel()
                .frame(minWidth: 320)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 6) {
                    if model.isRunning { ProgressView().controlSize(.small) }
                    Text(model.status).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.refreshPending() } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                    .disabled(model.isRunning || model.isScanning)
                    .help("Count files waiting for upload")
                Button { model.run(dryRun: true) } label: { Label("Dry run", systemImage: "eye") }
                    .disabled(model.isRunning)
                    .help("Show what would be uploaded, without uploading")
                if model.isRunning {
                    Button(role: .destructive) { model.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                } else {
                    Button { model.run() } label: { Label("Upload now", systemImage: "arrow.up.circle.fill") }
                        .help("Upload new photos now")
                }
            }
        }
        .navigationTitle("GPhotos Push")
    }
}

// MARK: - Folders

private struct FoldersSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            VStack(spacing: 0) {
                if model.settings.sources.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus").font(.largeTitle).foregroundStyle(.secondary)
                        Text("No folders yet").font(.headline)
                        Text("Add your top-level photo folders. Each one becomes an album in Google Photos and/or Apple Photos, with all subfolders included.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28)
                } else {
                    ForEach($model.settings.sources) { $source in
                        FolderRow(source: $source)
                        if source.id != model.settings.sources.last?.id { Divider().padding(.leading, 44) }
                    }
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))

            HStack {
                Button { model.addFolders() } label: { Label("Add folder…", systemImage: "plus") }
                Spacer()
                if model.isScanning {
                    ProgressView().controlSize(.small)
                    Text("Scanning…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(model.totalPending) file(s) waiting")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            SectionHeader("Folders", systemImage: "folder")
        }
    }
}

private struct FolderRow: View {
    @EnvironmentObject var model: AppModel
    @Binding var source: SourceFolder

    var body: some View {
        HStack(spacing: 12) {
            Toggle("", isOn: $source.enabled)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .help("Include this folder in uploads")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack")
                        .foregroundStyle(.secondary)
                        .help("Album name")
                    TextField("Album name", text: $source.album)
                        .textFieldStyle(.plain)
                        .font(.body.weight(.medium))
                }
                Text(source.path)
                    .font(.caption)
                    .foregroundStyle(source.exists ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(source.exists ? source.path : "Folder not found: \(source.path)")
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 4) {
                DestinationChip(destination: .google, isOn: $source.google,
                                count: model.pending[source.id]?.google, active: source.enabled)
                DestinationChip(destination: .apple, isOn: $source.apple,
                                count: model.pending[source.id]?.apple, active: source.enabled)
            }
            .onChange(of: source.google) { model.refreshPending() }
            .onChange(of: source.apple) { model.refreshPending() }

            Menu {
                Button("Show in Finder") { model.reveal(source) }
                Divider()
                Button("Remove", role: .destructive) { model.remove(source) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .opacity(source.enabled ? 1 : 0.55)
    }
}

/// A small on/off pill per destination, showing how many files are waiting.
private struct DestinationChip: View {
    let destination: Destination
    @Binding var isOn: Bool
    let count: Int?
    let active: Bool

    var body: some View {
        let n = count ?? 0
        let highlight = isOn && active && n > 0
        Button { isOn.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                Text(destination.short)
                if isOn {
                    Text(count == nil ? "–" : n == 0 ? "✓" : "\(n)")
                        .monospacedDigit()
                        .fontWeight(.semibold)
                }
            }
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(minWidth: 96, alignment: .leading)
            .background(highlight ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(isOn ? 0.12 : 0.05),
                        in: Capsule())
            .foregroundStyle(highlight ? Color.accentColor : isOn ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(isOn
              ? "\(destination.title): \(n == 0 ? "up to date" : "\(n) file(s) waiting") – click to turn off"
              : "Click to also send this folder to \(destination.title)")
    }
}

// MARK: - Options

private struct OptionsSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            Card {
                HStack {
                    Toggle("Only files added or changed in the last", isOn: $model.settings.limitDays)
                    Stepper(value: $model.settings.days, in: 1...3650) {
                        Text("\(model.settings.days) days").monospacedDigit()
                    }
                    .disabled(!model.settings.limitDays)
                }
                .onChange(of: model.settings.limitDays) { model.refreshPending() }
                .onChange(of: model.settings.days) { model.refreshPending() }

                Toggle("Google: upload to library only (no albums)", isOn: $model.settings.libraryOnly)

                Divider()

                HStack {
                    Toggle("Upload automatically every day after", isOn: $model.settings.autoDaily)
                    Picker("", selection: $model.settings.autoHour) {
                        ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!model.settings.autoDaily)
                }
                Text("Runs while the app is open (in the menu bar). Best on an always-on Mac.")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Launch at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }))
            }
        } header: {
            SectionHeader("Options", systemImage: "slider.horizontal.3")
        }
    }
}

// MARK: - rclone

private struct RcloneSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            Card {
                LabeledContent("rclone") {
                    HStack {
                        TextField("/opt/homebrew/bin/rclone", text: $model.settings.rclonePath)
                            .textFieldStyle(.roundedBorder)
                        Image(systemName: model.rcloneFound ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(model.rcloneFound ? .green : .red)
                            .help(model.rcloneFound ? "rclone found" : "rclone not found – brew install rclone")
                    }
                }
                LabeledContent("Remote") {
                    HStack {
                        TextField("gphotos", text: $model.settings.remote)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 180)
                        Button("Test connection") { model.testConnection() }
                        Spacer()
                    }
                }
                Text("Set up the remote once in Terminal with `rclone config` (type: google photos, your own client ID).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            SectionHeader("Google Photos connection", systemImage: "link")
        }
    }
}

// MARK: - Apple Photos

private struct ApplePhotosSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            Card {
                LabeledContent("Access") {
                    HStack {
                        Image(systemName: model.appleStatus == .authorized ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(model.appleStatus == .authorized ? .green : .orange)
                        Text(ApplePhotos.statusText)
                        Spacer()
                        if model.appleStatus == .notDetermined {
                            Button("Allow access…") { model.requestApplePhotosAccess() }
                        } else if model.appleStatus != .authorized {
                            Button("Open Privacy Settings…") { model.openPhotosPrivacySettings() }
                        }
                    }
                }
                LabeledContent("Folder in Photos") {
                    TextField("GPhotos Push", text: $model.settings.appleFolder)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                }
                Text("Albums are created inside this folder in Apple Photos (leave empty for top level). Photos are copied into the library; your files are never moved. With iCloud Photos on, they sync to your other devices.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            SectionHeader("Apple Photos", systemImage: "photo.on.rectangle.angled")
        }
        .onAppear { model.refreshAppleStatus() }
    }
}

// MARK: - Baseline

private struct BaselineSection: View {
    @EnvironmentObject var model: AppModel
    @State private var date = DateComponents(calendar: .current, year: 2026, month: 8, day: 10).date ?? Date()
    @State private var confirm = false
    @State private var target = "both"

    private var destinations: [Destination] {
        switch target {
        case "google": return [.google]
        case "apple": return [.apple]
        default: return [.google, .apple]
        }
    }

    var body: some View {
        Section {
            Card {
                Text("Skip files that are already in Google or Apple Photos (for example from the old Google Drive backup). Files modified before this date are recorded as uploaded, without uploading.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    DatePicker("Older than", selection: $date, displayedComponents: .date)
                        .fixedSize()
                    Picker("for", selection: $target) {
                        Text("Google & Apple").tag("both")
                        Text("Google").tag("google")
                        Text("Apple").tag("apple")
                    }
                    .fixedSize()
                    Spacer()
                    Button("Mark as uploaded…") { confirm = true }
                        .disabled(model.isRunning || model.settings.sources.isEmpty)
                }
                Button("Show data folder in Finder") { model.revealDataFolder() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        } header: {
            SectionHeader("Already uploaded", systemImage: "checkmark.seal")
        }
        .confirmationDialog("Mark all files modified before \(date.formatted(date: .long, time: .omitted)) as already uploaded?",
                            isPresented: $confirm) {
            Button("Mark as uploaded") { model.markDone(before: date, destinations: destinations) }
        } message: {
            Text("They won't be uploaded. Use this once, for photos that are already in Google Photos.")
        }
    }
}

// MARK: - Log

private struct LogPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                SectionHeader("Log", systemImage: "text.alignleft")
                Spacer()
                Button("Clear") { model.clearLog() }
                    .buttonStyle(.borderless)
                    .disabled(model.log.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.log) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(line.time.formatted(date: .omitted, time: .standard))
                                    .foregroundStyle(.tertiary)
                                Text(line.text)
                                    .foregroundStyle(color(for: line.text))
                                    .textSelection(.enabled)
                            }
                            .font(.system(.caption, design: .monospaced))
                            .id(line.id)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.log.last?.id) {
                    if let id = model.log.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
            .overlay {
                if model.log.isEmpty {
                    Text("Nothing yet – press Upload now or Dry run.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func color(for text: String) -> Color {
        if text.contains("✖") || text.contains("ERROR") { return .red }
        if text.contains("⚠︎") || text.contains("NOTICE") { return .orange }
        if text.contains("✔") || text.hasPrefix("──") { return .primary }
        return .secondary
    }
}

// MARK: - Helpers

private struct SectionHeader: View {
    let title: String
    let systemImage: String
    init(_ title: String, systemImage: String) { self.title = title; self.systemImage = systemImage }
    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }
}
