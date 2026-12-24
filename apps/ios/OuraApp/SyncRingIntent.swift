import AppIntents
import Foundation

struct SyncRingIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Ring"
    static let description = IntentDescription("Sync the ring you paired in Oura Seam. Keep it near your iPhone.")
    static let openAppWhenRun = false

    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let complete = try await BackgroundRingSync.shared.syncFromShortcut()
        if !complete {
            return .result(dialog: "Ring sync finished. Return to Oura Seam to retry the Apple Health export.")
        }
        return .result(dialog: "Ring sync finished.")
    }
}

struct OpenOuraShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncRingIntent(),
            phrases: ["Sync my ring with \(.applicationName)"],
            shortTitle: "Sync Ring",
            systemImageName: "arrow.clockwise"
        )
    }
}
