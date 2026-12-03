import SwiftUI

@main
struct GPhotosPushApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(model)
        } label: {
            Image(systemName: model.isRunning ? "arrow.up.circle.fill" : "photo.stack")
        }
        .menuBarExtraStyle(.window)

        Window("GPhotos Push", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1040, height: 700)
        .defaultLaunchBehavior(.suppressed)   // start quietly in the menu bar
    }
}
