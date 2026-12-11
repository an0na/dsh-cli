import Foundation

/// Login auto-start via a LaunchAgent plist (works on macOS 12, no SMAppService needed).
enum AutoLaunch {
    static let label = "com.shifeng.dsh-cli"
    static var plistPath: String {
        NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist"
    }

    static func isEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }

    /// Keeps an existing login item working after the app bundle was renamed: the plist stores the
    /// executable's path, so it is rewritten when that path no longer exists.
    static func repair(appPath: String) {
        guard isEnabled(),
              let data = FileManager.default.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let exec = (plist["ProgramArguments"] as? [String])?.first,
              !FileManager.default.fileExists(atPath: exec) else { return }
        _ = setEnabled(true, appPath: appPath)
    }

    static func setEnabled(_ on: Bool, appPath: String) -> Bool {
        let fm = FileManager.default
        let uid = String(getuid())
        if on {
            let dir = (plistPath as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let exec = appPath + "/Contents/MacOS/DSHCLI"
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key><string>\(label)</string>
                <key>ProgramArguments</key>
                <array>
                    <string>\(exec)</string>
                </array>
                <key>RunAtLoad</key><true/>
                <key>LaunchOnlyOnce</key><true/>
            </dict>
            </plist>
            """
            do {
                try plist.write(toFile: plistPath, atomically: true, encoding: .utf8)
            } catch { return false }
            // No bootstrap here: RunAtLoad would launch a second instance (and a second menu bar
            // icon) right now. The plist alone takes effect at the next login, which is the promise.
        } else {
            let out = runCommand(executable: "/bin/launchctl", arguments: ["bootout", "gui/\(uid)/\(label)"], timeout: 10)
            if out.code != 0 {
                _ = runCommand(executable: "/bin/launchctl", arguments: ["remove", label], timeout: 10)
            }
            try? fm.removeItem(atPath: plistPath)
        }
        return true
    }
}
