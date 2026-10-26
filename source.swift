import AppKit
import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "archivebox")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)

            Text("画像アーカイブ容量削減")
                .font(.title)

            Text("プロジェクトの初期構成です。容量削減機能は未実装です。")
                .foregroundStyle(.secondary)
        }
        .padding(32)
        .frame(minWidth: 620, minHeight: 420)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct ImageArchiveReducerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("画像アーカイブ容量削減") {
            ContentView()
        }
    }
}
