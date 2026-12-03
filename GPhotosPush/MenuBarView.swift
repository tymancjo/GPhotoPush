import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "photo.stack")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("GPhotos Push").font(.headline)
                    Text(model.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if model.isRunning { ProgressView().controlSize(.small) }
            }

            HStack {
                Stat(value: model.isScanning ? "…" : "\(model.totalPending)", label: "pending")
                Divider().frame(height: 28)
                Stat(value: "\(model.settings.sources.filter(\.enabled).count)", label: "folders")
                Divider().frame(height: 28)
                Stat(value: model.settings.lastRun.map { $0.formatted(.relative(presentation: .named)) } ?? "never",
                     label: "last run")
            }

            if model.isRunning {
                Button(role: .destructive) { model.cancel() } label: {
                    Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            } else {
                Button { model.run() } label: {
                    Label("Upload now", systemImage: "arrow.up.circle.fill").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }

            HStack {
                Button("Open window…") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { if !model.isRunning { model.refreshPending() } }
    }
}

private struct Stat: View {
    let value: String
    let label: String
    var body: some View {
        VStack(spacing: 1) {
            Text(value).font(.system(.body, design: .rounded).weight(.semibold)).lineLimit(1)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}
