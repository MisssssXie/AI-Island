import XCTest
@testable import AI_Island

final class AgyIntegrationTests: XCTestCase {

    // MARK: - AgentSource & HookEvent

    func testAgentSourceParsesAgyAndLegacySources() {
        XCTAssertEqual(AgentSource.from(nil), .claude)
        XCTAssertEqual(AgentSource.from("claude"), .claude)
        XCTAssertEqual(AgentSource.from("codex"), .codex)
        XCTAssertEqual(AgentSource.from("copilot"), .copilot)
        XCTAssertEqual(AgentSource.from("agy"), .agy)
        XCTAssertEqual(AgentSource.agy.displayName, "Agy")
    }

    func testHookEventDecodesAgyPayloadAndDeterminesPhases() throws {
        let json = """
        {
          "session_id": "conv-1234",
          "cwd": "/tmp/demo",
          "event": "PreInvocation",
          "status": "processing",
          "pid": 4242,
          "tty": "/dev/ttys001",
          "source": "agy",
          "transcript_path": "/tmp/demo/transcript_full.jsonl",
          "last_user_input": "Hello Agy"
        }
        """.data(using: .utf8)!

        let event = try JSONDecoder().decode(HookEvent.self, from: json)
        XCTAssertEqual(event.agentSource, .agy)
        XCTAssertEqual(event.sessionId, "conv-1234")
        XCTAssertEqual(event.lastUserInput, "Hello Agy")
        XCTAssertEqual(event.transcriptPath, "/tmp/demo/transcript_full.jsonl")
        XCTAssertEqual(event.determinePhase(), .processing)
        XCTAssertEqual(event.sessionPhase, .processing)
        XCTAssertFalse(event.expectsResponse)
    }

    // MARK: - AgyHookInstaller

    func testAgyHookInstallerPreservesExistingHooksAndUninstallsCleanly() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-hook-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hooksFile = tempDir.appendingPathComponent("hooks.json")

        // Seed file with unrelated third-party hooks (matching real ~/.gemini/config/hooks.json).
        let seed: [String: Any] = [
            "orca-status": [
                "PreInvocation": [["type": "command", "command": "/bin/true", "timeout": 10]],
                "Stop": [["type": "command", "command": "/bin/true", "timeout": 10]],
            ],
            "cfb-plans": [
                "enabled": true,
                "Stop": [["type": "command", "command": "/bin/true", "timeout": 5]],
            ],
        ]
        let seedData = try JSONSerialization.data(withJSONObject: seed, options: [.prettyPrinted])
        try seedData.write(to: hooksFile)

        // Install claude-island hook
        let testCommand = "python3 '/tmp/claude-island-state.py' --source agy"
        AgyHookInstaller.installHooks(at: hooksFile, command: testCommand)
        XCTAssertTrue(AgyHookInstaller.isInstalled(at: hooksFile))

        // Verify schema and coexistence
        let installedData = try Data(contentsOf: hooksFile)
        let installed = try XCTUnwrap(JSONSerialization.jsonObject(with: installedData) as? [String: Any])
        XCTAssertNotNil(installed["orca-status"], "Existing orca-status hook must be preserved")
        XCTAssertNotNil(installed["cfb-plans"], "Existing cfb-plans hook must be preserved")

        let ours = try XCTUnwrap(installed[AgyHookInstaller.hookName] as? [String: Any])
        XCTAssertEqual(ours["enabled"] as? Bool, true)
        // Flat handler arrays
        for flatEvent in ["SessionStart", "PreInvocation", "Stop"] {
            let handlers = try XCTUnwrap(ours[flatEvent] as? [[String: Any]], "\(flatEvent) should be flat array")
            XCTAssertEqual(handlers.count, 1)
            XCTAssertEqual(handlers.first?["command"] as? String, testCommand)
        }
        // Grouped matcher arrays
        for groupedEvent in ["PreToolUse", "PostToolUse"] {
            let groups = try XCTUnwrap(ours[groupedEvent] as? [[String: Any]], "\(groupedEvent) should be grouped array")
            XCTAssertEqual(groups.first?["matcher"] as? String, "*")
            let innerHooks = try XCTUnwrap(groups.first?["hooks"] as? [[String: Any]])
            XCTAssertEqual(innerHooks.first?["command"] as? String, testCommand)
        }

        // Uninstall removes only claude-island
        AgyHookInstaller.uninstall(at: hooksFile)
        XCTAssertFalse(AgyHookInstaller.isInstalled(at: hooksFile))

        let afterData = try Data(contentsOf: hooksFile)
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: afterData) as? [String: Any])
        XCTAssertNil(after[AgyHookInstaller.hookName])
        XCTAssertNotNil(after["orca-status"])
        XCTAssertNotNil(after["cfb-plans"])
    }

    // MARK: - SessionStore Agy Lifecycle

    func testAgySessionLifecycleTransitionsThroughSessionStore() async {
        let store = SessionStore.shared
        let sessionId = "agy-ut-\(UUID().uuidString)"
        let pid = Int(getpid())
        let cwd = "/tmp/agy-ut-project"

        defer {
            Task { await store.process(.sessionEnded(sessionId: sessionId)) }
        }

        // 1. SessionStart -> waitingForInput (.happy)
        await store.process(.hookReceived(HookEvent(
            sessionId: sessionId,
            cwd: cwd,
            event: "SessionStart",
            status: "waiting_for_input",
            pid: pid,
            tty: nil,
            tool: nil,
            toolInput: nil,
            toolUseId: nil,
            notificationType: nil,
            message: nil,
            source: "agy",
            transcriptPath: nil,
            codexHost: nil,
            agentId: nil,
            lastUserInput: "Fix the bug"
        )))
        var state = await store.session(for: sessionId)
        XCTAssertEqual(state?.source, .agy)
        XCTAssertEqual(state?.phase, .waitingForInput)
        XCTAssertEqual(state?.phase.crabPose, .happy)
        XCTAssertEqual(state?.lastUserMessage, "Fix the bug")

        // 2. PreInvocation -> processing (.working)
        await store.process(.hookReceived(HookEvent(
            sessionId: sessionId,
            cwd: cwd,
            event: "PreInvocation",
            status: "processing",
            pid: pid,
            tty: nil,
            tool: nil,
            toolInput: nil,
            toolUseId: nil,
            notificationType: nil,
            message: nil,
            source: "agy",
            lastUserInput: "Fix the bug"
        )))
        state = await store.session(for: sessionId)
        XCTAssertEqual(state?.phase, .processing)
        XCTAssertEqual(state?.phase.crabPose, .working)

        // 3. PreToolUse -> processing (.working) + lastToolName populated
        await store.process(.hookReceived(HookEvent(
            sessionId: sessionId,
            cwd: cwd,
            event: "PreToolUse",
            status: "running_tool",
            pid: pid,
            tty: nil,
            tool: "run_command",
            toolInput: ["CommandLine": AnyCodable("echo hi")],
            toolUseId: "call_1",
            notificationType: nil,
            message: nil,
            source: "agy",
            lastUserInput: "Fix the bug"
        )))
        state = await store.session(for: sessionId)
        XCTAssertEqual(state?.phase, .processing)
        XCTAssertEqual(state?.lastToolName, "run_command")

        // 4. Stop -> waitingForInput (.happy)
        await store.process(.hookReceived(HookEvent(
            sessionId: sessionId,
            cwd: cwd,
            event: "Stop",
            status: "waiting_for_input",
            pid: pid,
            tty: nil,
            tool: nil,
            toolInput: nil,
            toolUseId: nil,
            notificationType: nil,
            message: nil,
            source: "agy",
            lastUserInput: "Fix the bug"
        )))
        state = await store.session(for: sessionId)
        XCTAssertEqual(state?.phase, .waitingForInput)
        XCTAssertEqual(state?.phase.crabPose, .happy)

        // 5. Trailing PostToolUse arriving late after Stop must NOT revive processing
        await store.process(.hookReceived(HookEvent(
            sessionId: sessionId,
            cwd: cwd,
            event: "PostToolUse",
            status: "processing",
            pid: pid,
            tty: nil,
            tool: "run_command",
            toolInput: nil,
            toolUseId: "call_1",
            notificationType: nil,
            message: nil,
            source: "agy"
        )))
        state = await store.session(for: sessionId)
        XCTAssertEqual(state?.phase, .waitingForInput)

        // Cleanup
        await store.process(.sessionEnded(sessionId: sessionId))
        let removed = await store.session(for: sessionId)
        XCTAssertNil(removed)
    }
}
