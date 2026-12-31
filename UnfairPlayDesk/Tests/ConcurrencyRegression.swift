import Foundation
import Darwin

extension DesktopRegression {
    @MainActor static func concurrencyRegression(root: URL) async throws {
        try Core.privateDirectory(root)
        await exerciseRegions()
        try await exerciseRecovery(root: root)
        try await exerciseChannelCancellation()
        try await exerciseProcessOutput()
    }

    private static func exerciseRegions() async {
        defer { StorefrontRegions.resetDynamicForTesting() }
        await withTaskGroup(of: Void.self) { group in
            for lane in 0..<8 {
                group.addTask {
                    for index in 0..<32 {
                        let id = String(9_000_000 + lane * 32 + index)
                        let code = lane.isMultiple(of: 2) ? "XZ" : "US"
                        StorefrontRegions.registerDynamic(storeFront: id, countryCode: code)
                        precondition(StorefrontRegions.country(forStoreFront: id) == code)
                        precondition(StorefrontRegions.matches(id).first?.id == code)
                        if code == "XZ" {
                            precondition(StorefrontRegions.matches(code).first?.id == code)
                        }
                    }
                }
            }
        }
        precondition(StorefrontRegions.defaultOrder(current: "XZ").filter { $0.id == "XZ" }.count == 1)
        print("PASS  Concurrent storefront updates and lookups maintain both indexes")
    }

    private static func exerciseRecovery(root: URL) async throws {
        let account = UUID()
        let target = root.appendingPathComponent("online/result.ipa")
        let parent = target.deletingLastPathComponent()
        let offline = root.appendingPathComponent("offline")
        try Core.privateDirectory(parent)
        let active = try WorkStage.create(beside: target, root: root, accountID: account)
        let jobs = try (0..<12).map { _ in try WorkStage.create(beside: target, root: root, accountID: account) }
        try FileManager.default.moveItem(at: parent, to: offline)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for job in jobs {
                group.addTask {
                    do { try job.cleanup(); preconditionFailure("offline job was removed") }
                    catch is DeskError {}
                }
            }
            try await group.waitForAll()
        }
        let waiting = try WorkStage.unresolved(for: account, root: root)
        precondition(Set(waiting.map(\.id)) == Set(jobs.map(\.id)))
        try FileManager.default.moveItem(at: offline, to: parent)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for job in jobs {
                group.addTask { try job.cleanup() }
                group.addTask { try WorkStage.recover(root: root) }
            }
            try await group.waitForAll()
        }
        let remaining = try WorkStage.unresolved(for: account, root: root)
        precondition(remaining.isEmpty && FileManager.default.fileExists(atPath: active.directory.path))
        for job in jobs {
            precondition(!FileManager.default.fileExists(atPath: job.directory.path))
            precondition(!FileManager.default.fileExists(atPath: job.registry.path))
        }
        try active.cleanup()
        print("PASS  Concurrent recovery and cleanup preserve the active job and remove 12 pending jobs")
    }

    // Keep the simulated peer open without sending any request or accessing the keychain.
    private static func exerciseChannelCancellation() async throws {
        for _ in 0..<24 {
            let channel = try SessionKeyChannel()
            let peer = dup(channel.child.fileDescriptor)
            guard peer >= 0 else { throw POSIXError(.EMFILE) }
            defer { close(peer) }
            channel.serve(account: UUID(), deleting: false)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { channel.cancel() } }
            }
            var pending = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            precondition(poll(&pending, 1, 2000) == 1)
            var byte: UInt8 = 0
            precondition(recv(peer, &byte, 1, MSG_DONTWAIT) == 0)
        }
        print("PASS  Repeated concurrent cancellation wakes idle channels without sending any data")
    }

    @MainActor private static func exerciseProcessOutput() async throws {
        let runner = Runner(verify: {})
        for index in 0..<16 {
            let text = "\(index)-" + String(repeating: "片段-\(index)·", count: 3000) + "-结束\(index)"
            let succeeded = await withCheckedContinuation { continuation in
                runner.launch(URL(fileURLWithPath: "/bin/zsh"), ["-f", "-c", #"printf '%s' "$1""#, "fixture", text],
                              title: "output") { ok in
                    MainActor.preconditionIsolated()
                    precondition(runner.output == text, "out-of-order or incomplete terminal output")
                    precondition(runner.process == nil && Runner.active[runner.id] == nil)
                    continuation.resume(returning: ok)
                }
            }
            precondition(succeeded)
        }
        print("PASS  16 immediate child exits preserve full UTF-8 output before main actor callbacks")
    }
}
