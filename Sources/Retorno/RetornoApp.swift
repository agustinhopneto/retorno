import SwiftUI

@main
struct RetornoApp: App {
    @State private var controller = MonitorController()

    var body: some Scene {
        MenuBarExtra {
            MonitorView(controller: controller)
        } label: {
            Image(systemName: controller.isRunning ? "ear.fill" : "ear")
        }
        .menuBarExtraStyle(.window)
    }
}
