//
//  AgyHookInstaller.swift
//  ClaudeIsland
//
//  Installs the shared claude-island-state.py hook into Antigravity (`agy`)'s
//  global hooks file (~/.gemini/config/hooks.json) under a dedicated top-level
//  named hook entry ("claude-island") as `--source agy`.
//
//  Antigravity's hooks.json schema differs from Claude/Codex:
//   - Top-level keys are hook names (e.g. "claude-island", "orca-status"),
//     allowing independent tools to coexist cleanly in the same file.
//   - `SessionStart`, `PreInvocation`, and `Stop` use a FLAT list of handler
//     objects directly.
//   - `PreToolUse` and `PostToolUse` use a GROUPED list with `matcher` and
//     nested `hooks` array.
//

import Foundation
import os.log

private let logger = Logger(subsystem: "com.claudeisland", category: "AgyHooks")

enum AgyHookInstaller {

    /// Top-level hook name owned by AI Island inside `~/.gemini/config/hooks.json`.
    static let hookName = "claude-island"

    /// Marker used to detect our hook script inside the config.
    private static let scriptMarker = "claude-island-state.py"

    // MARK: - Install

    /// Install or refresh our Antigravity hooks in `~/.gemini/config/hooks.json`.
    /// Never throws — failures must not block Claude/Codex install or crash launch.
    static func installIfNeeded() {
        guard let configDir = agyConfigDir() else {
            logger.debug("No Antigravity installation detected; skipping Agy hook install")
            return
        }
        installHooks(at: configDir.appendingPathComponent("hooks.json"))
    }

    /// Install our `"claude-island"` named hook into `hooksFile`, preserving all
    /// other top-level hooks (such as `orca-status`, `cfb-plans`, user hooks).
    static func installHooks(at hooksFile: URL, command: String? = nil) {
        let cmd = command ?? hookCommand()

        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: hooksFile),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = existing
        }

        json[hookName] = hookSpec(command: cmd)

        guard let newData = try? JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        ) else { return }

        // Skip no-op rewrites so we don't needlessly touch shared hooks.json.
        if let oldData = try? Data(contentsOf: hooksFile),
           let oldObj = try? JSONSerialization.jsonObject(with: oldData),
           let oldNormalized = try? JSONSerialization.data(withJSONObject: oldObj, options: [.prettyPrinted, .sortedKeys]),
           oldNormalized == newData {
            logger.debug("Agy hooks.json unchanged at \(hooksFile.path, privacy: .public)")
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: hooksFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try newData.write(to: hooksFile)
            logger.info("Installed Agy hooks at \(hooksFile.path, privacy: .public)")
        } catch {
            logger.error("Failed to write Agy hooks at \(hooksFile.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Build the Antigravity named hook spec for `"claude-island"`.
    static func hookSpec(command: String) -> [String: Any] {
        let flatHandler: [[String: Any]] = [
            ["type": "command", "command": command, "timeout": 5]
        ]
        let groupedHandler: [[String: Any]] = [
            [
                "matcher": "*",
                "hooks": flatHandler,
            ]
        ]

        return [
            "enabled": true,
            "SessionStart": flatHandler,
            "PreInvocation": flatHandler,
            "PreToolUse": groupedHandler,
            "PostToolUse": groupedHandler,
            "Stop": flatHandler,
        ]
    }

    /// Stable command string pointing at the shared hook script.
    private static func hookCommand() -> String {
        "\(HookInstaller.detectPython()) \(ClaudePaths.hookScriptShellPath) --source agy"
    }

    // MARK: - Uninstall / status

    /// Remove only our `"claude-island"` top-level hook entry, leaving all other
    /// tools' hooks intact.
    static func uninstall() {
        guard let hooksFile = defaultHooksFile() else { return }
        uninstall(at: hooksFile)
    }

    static func uninstall(at hooksFile: URL) {
        guard let data = try? Data(contentsOf: hooksFile),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        guard json.removeValue(forKey: hookName) != nil else { return }

        if let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: hooksFile)
            logger.info("Removed Agy hooks from \(hooksFile.path, privacy: .public)")
        }
    }

    static func isInstalled() -> Bool {
        guard let hooksFile = defaultHooksFile() else { return false }
        return isInstalled(at: hooksFile)
    }

    static func isInstalled(at hooksFile: URL) -> Bool {
        guard let data = try? Data(contentsOf: hooksFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = json[hookName] as? [String: Any] else {
            return false
        }
        if let enabled = entry["enabled"] as? Bool, !enabled {
            return false
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: entry),
              let text = String(data: encoded, encoding: .utf8) else {
            return false
        }
        return text.contains(scriptMarker)
    }

    // MARK: - Config directory discovery

    private static func defaultHooksFile() -> URL? {
        guard let configDir = agyConfigDir() else { return nil }
        return configDir.appendingPathComponent("hooks.json")
    }

    /// Returns `~/.gemini/config` when Antigravity is present on this machine.
    private static func agyConfigDir() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let configDir = home.appendingPathComponent(".gemini/config")

        if fm.fileExists(atPath: configDir.path) {
            return configDir
        }

        // If ~/.gemini/antigravity* or ~/.local/bin/agy exists, ~/.gemini/config
        // is still the global customization root (created on write).
        let indicators = [
            home.appendingPathComponent(".gemini/antigravity-cli").path,
            home.appendingPathComponent(".gemini/antigravity").path,
            home.appendingPathComponent(".local/bin/agy").path,
        ]
        if indicators.contains(where: { fm.fileExists(atPath: $0) }) {
            return configDir
        }

        return nil
    }
}
