import SwiftUI

@main
struct VixenApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 640, height: 420)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
