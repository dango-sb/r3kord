import AppKit

/// Offers to move the app into /Applications so Spotlight (⌘ Space) can find it.
@MainActor
enum Installer {
    static let destination = URL(fileURLWithPath: "/Applications/r3cord.app")

    /// Returns true if the app was moved and is relaunching from Applications.
    static func offerMoveIfNeeded() -> Bool {
        let path = Bundle.main.bundlePath
        guard path.hasSuffix(".app"),
              !path.hasPrefix("/Applications/"),
              !UserDefaults.standard.bool(forKey: "dontAskMoveToApplications") else { return false }

        let alert = NSAlert()
        alert.messageText = "Move r3cord to Applications?"
        alert.informativeText = "Then you can open it any time with ⌘ Space → r3cord."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: "dontAskMoveToApplications")
        }
        guard response == .alertFirstButtonReturn else { return false }

        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destination.path) {
                try fm.trashItem(at: destination, resultingItemURL: nil)
            }
            try fm.copyItem(at: Bundle.main.bundleURL, to: destination)
        } catch {
            let failed = NSAlert(error: error)
            failed.informativeText = "Drag r3cord into the Applications folder in Finder instead."
            failed.runModal()
            return false
        }

        run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", destination.path])
        run("/usr/bin/mdimport", [destination.path])   // index for Spotlight right away

        // A copy launched straight from Downloads runs from a hidden temporary path;
        // only remove the original when it is the real file.
        if !path.contains("/AppTranslocation/") {
            try? fm.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
        }

        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: destination, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        return true
    }

    private static func run(_ tool: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        do {
            try process.run()
            process.waitUntilExit()
        } catch {}
    }
}
