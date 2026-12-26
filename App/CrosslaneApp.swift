import SwiftUI

@main
struct CrosslaneApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("CrossLane", systemImage: model.iconName) {
            ContentView(model: model)
                .onAppear { model.startPolling() }
                .onDisappear { model.stopPolling() }
        }
        .menuBarExtraStyle(.window)
    }
}
