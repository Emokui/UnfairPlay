import Foundation
import Darwin

@main struct DesktopRegression {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("desk-ui-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("sample.ipa")
        let sub = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let b = sub.appendingPathComponent("sample.ipa")
        try Data("one".utf8).write(to: a)
        try Data("two".utf8).write(to: b)
        let original = try Core.fileStamp(a)!
        let entry = DownloadedIPA(url: a, appName: "old", stamp: original)
        let expected = [entry.id: original, b.standardizedFileURL.path: try Core.fileStamp(b)!]
        let before = await entry.check()
        precondition(before == nil)
        try Data("replacement".utf8).write(to: a, options: .atomic)
        let after = await entry.check()
        precondition(after != nil && IPAFileFact.read(a).issue(expected: nil) != nil)
        var moved: [URL] = []
        let result = Core.recycleIPAs([a, b], expected: expected) { moved.append($0) }
        precondition(moved == [b] && result.failures.count == 1 && result.removed.count == 1)
        precondition(IPAFileFact.read(root.appendingPathComponent("offline.ipa")) == .missing)
        precondition(IPAFileFact.denied.issue(expected: original) != nil)
        print("PASS  File replacement, duplicate names, missing, inaccessible and unstamped files")

        let meta = try JSONDecoder().decode(IPAMetadata.self, from: Data(#"{"path":"sample.ipa","status":"clear","version":"1.0"}"#.utf8))
        let stale = IPAStatusEntry(stamp: original, metadata: meta, icon: nil)
        let unchanged = stale.saved(at: b, stamp: try Core.fileStamp(b)!)
        var cache = [a: stale, b: unchanged]
        let scan = IPAFolderScan(folder: root, revision: 1, additionalFiles: [], selection: [])
        await scan.updateStatuses(for: [a, b], cache: { cache }, apply: { cache = $0 }, read: { _, base in
            precondition(base[a] == nil)
            return [:]
        })
        precondition(cache[a] == nil && cache[b]?.stamp == unchanged.stamp)
        let fresh = stale.saved(at: a, stamp: try Core.fileStamp(a)!)
        await scan.updateStatuses(for: [a], cache: { cache }, apply: { cache = $0 }, read: { _, _ in
            cache[a] = fresh
            return [a: stale]
        })
        precondition(cache[a]?.stamp == fresh.stamp)
        print("PASS  Empty inspection and stale completion cannot overwrite newer metadata")

        let error = "name@example.com /Users/example/Downloads/example.ipa\nhttps://example.org/?token=DEMO_PRIVATE\nextra=DEMO_VALUE"
        let copy = TaskDiagnostic.safeDetail(error, secrets: ["DEMO_VALUE"])
        let report = TaskDiagnostic(title: "Test", tool: "Test").report(detail: error, output: "", secrets: ["DEMO_VALUE"])
        for text in [copy, report] {
            for marker in ["name@example.com", "/Users/example/", "DEMO_PRIVATE", "DEMO_VALUE"] {
                precondition(!text.contains(marker))
            }
        }
        let service = TaskDiagnostic.safeDetail("https://updates.cdn-apple.com/secret/path?token=DEMO TLS handshake timeout")
        precondition(service == "updates.cdn-apple.com TLS handshake timeout")
        print("PASS  Shared redaction of error summary and report")

        let rows = try CatalogService.parseHistory(Data(#"[{"id":true},{"id":"000123","version":"1.0"},{"id":123},{"id":124,"version":"1.0"}]"#.utf8))
        let catalog = DownloadCatalog()
        catalog.versions = rows
        precondition(rows.map(\.id) == ["124","123"] && Core.appID("000123") == "123")
        precondition(catalog.submittedVersion(in: rows) == nil)
        precondition(catalog.applyVersion("000123"))
        precondition(!catalog.applyVersion("abc") && catalog.selectedVersion == "123")
        precondition(catalog.submittedVersion(in: catalog.filteredVersions("1.0")) == "123")
        precondition(catalog.submittedVersion(in: catalog.filteredVersions("124")) == "124")
        precondition(catalog.submittedVersion(in: []) == nil)
        print("PASS  Canonical IDs, duplicate versions, invalid draft and selection")

        let id = UUID()
        let folder = root.appendingPathComponent("Sessions/\(id.uuidString.lowercased())")
        let session = folder.appendingPathComponent("session-v1.enc")
        func state() -> Core.SessionAvailability {
            Core.sessionAvailability(accountID: id, root: root, hasLegacyKeychainSession: { _ in false })
        }
        precondition(state() == .missing && state().needsLogin)
        try Core.privateDirectory(folder)
        try Data().write(to: session)
        precondition(state() == .invalid && state().needsLogin)
        try Data("placeholder".utf8).write(to: session)
        precondition(state() == .saved && state().usable)
        precondition(!Core.SessionAvailability.inaccessible.needsLogin && !Core.SessionAvailability.inaccessible.usable)
        print("PASS  Missing, invalid, saved and unreadable local sessions")

        let runner = Runner()
        func event(_ phase: String, _ message: String, _ done: Int = 0, _ total: Int = -1) {
            runner.append("{\"phase\":\"\(phase)\",\"message\":\"\(message)\",\"completed\":\(done),\"total\":\(total)}\n")
        }
        event("components", "准备", 3, 9)
        runner.append("unrelated 97%\r")
        precondition(runner.percentage == "33%")
        event("components", "准备", 9, 9)
        precondition(runner.componentsReady)
        event("download", "下载", 72, 100)
        event("stage", "下载连接中断，正在续传")
        precondition(runner.awaitingResume && runner.percentage == "72%" && runner.downloadSize?.contains("上次") == true)
        event("download", "重下", 0, 100)
        precondition(!runner.awaitingResume && runner.percentage == "0%")
        event("download", "未提供总量", 72)
        precondition(runner.percentage == nil && runner.downloadSize != nil)
        event("stage", "正在整理 IPA")
        precondition(runner.progress == nil && runner.downloadSize == nil)
        print("PASS  Component steps, retry presentation, restart, unknown total and cleanup")

        for abandon in [true, false] {
            let job = Runner(verify: {})
            let ok = await withCheckedContinuation { continuation in
                job.launch(URL(fileURLWithPath: "/usr/bin/true"), [], title: "synthetic", holdsCompletion: true) {
                    continuation.resume(returning: $0)
                }
            }
            precondition(ok && job.busy && job.diagnosticReport(detail: "").contains("结果  运行中"))
            _ = await job.saveFile { throw DeskError("synthetic save failure") }
            precondition(job.diagnosticReport(detail: "").contains("结果  失败"))
            if abandon { job.abandonSave() }
            else {
                _ = await job.saveFile { () }
                precondition(job.diagnosticReport(detail: "").contains("结果  运行中"))
            }
            job.finishCompletion()
            precondition(!job.busy && job.diagnosticReport(detail: "").contains(abandon ? "结果  已取消" : "结果  成功"))
        }
        print("PASS  Post-process completion, failed save, retry and abandon")

        var status = 200
        let check = UpdateChecker(fetch: { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"tag_name":"v1.6.2","draft":false,"prerelease":false}"#.utf8), response)
        }, versionProvider: { "1.6.1" })
        await check.check()
        for code in [503, 429] {
            status = code
            await check.check(manual: true)
            precondition(check.available == "v1.6.2" && check.message != nil)
        }
        status = 404
        await check.check(manual: true)
        precondition(check.available == nil)
        print("PASS  Update check keeps last result and distinguishes 503, rate limits and 404")
        try await regression162(root: root, session: session, id: id)
        try await downloadMetadataRegression(root: root)
        try await batchTrashRegression(root: root)
        try await postSaveRegression(root: root)
        try await legacyRewriteRegression(root: root)
        try copyConflictRegression(root: root)
        try offlineCleanupRegression(root: root)
        if let volume = ProcessInfo.processInfo.environment["DESK_TEST_VOLUME"] {
            let mount = URL(fileURLWithPath: volume, isDirectory: true)
            let target = mount.appendingPathComponent("desk-\(UUID().uuidString).ipa")
            defer { try? FileManager.default.removeItem(at: target) }
            let source = root.appendingPathComponent("other-volume.ipa")
            let bytes = Data("saved from a different volume".utf8)
            precondition(try! Core.fileStamp(root)!.device != Core.fileStamp(mount)!.device)
            for _ in 0..<2 {
                try bytes.write(to: source)
                try Core.OutputTarget(target).commit(source)
                precondition(try! Data(contentsOf: target) == bytes)
                precondition(try! Core.fileStamp(target)!.mode & 0o777 == 0o600)
                precondition(!FileManager.default.fileExists(atPath: source.path))
            }
            print("PASS  Real EXDEV fallback for new and existing destinations")
        }
    }

    @MainActor static func postSaveRegression(root: URL) async throws {
        let dir = root.appendingPathComponent(UUID().uuidString).standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = ["Fresh.ipa", "Fresh.decrypted.ipa"].map { dir.appendingPathComponent($0) }
        var selection = IPASelection()
        var cache = [URL: IPAStatusEntry]()
        let meta = try JSONDecoder().decode(IPAMetadata.self, from: Data(#"{"path":"sample.ipa","status":"clear","version":"1.0"}"#.utf8))
        for file in files {
            let temp = dir.appendingPathComponent(UUID().uuidString)
            try Data("new IPA".utf8).write(to: temp)
            try Core.OutputTarget(file).commit(temp)
            let stamp = try Core.fileStamp(file)!
            selection.add(file, stamp: stamp)
            cache[file] = IPAStatusEntry(stamp: stamp, metadata: meta, icon: nil)
        }
        let scan = IPAFolderScan(folder: dir, revision: 1, additionalFiles: files, selection: selection.files)
        let selected = selection
        var passes = 0
        await scan.updateStatuses(for: files, cache: { cache }, apply: { cache = $0 }, observed: { facts in
            passes += 1
            selection.discardChanged(facts)
        }, read: { _, baseline in
            usleep(5000)
            for f in files {
                precondition(setxattr(f.path, "local.unfairplay.afterSave", "x", 1, 0, 0) == 0)
            }
            return baseline
        })
        let facts = await selection.checkedFacts()
        if selected.stamps.values.allSatisfy({ $0.generation != nil }) {
            precondition(passes == 2 && selection == selected && cache.count == 2)
            precondition(!selection.discardChanged(facts))
            for f in files {
                precondition(cache[f]?.stamp == facts[f]?.stamp && cache[f]?.stamp != selection.stamps[f])
                precondition(selection.stamps[f]!.matchesIPA(IPAFileFact.readable(f).stamp))
            }
            print("PASS  Fresh download and output remain selected across metadata-only rescan")
        }
        var legacy = selected.stamps[files[0]]!
        legacy.generation = nil
        let old = DownloadedIPA(url: files[0], appName: "Test", stamp: legacy)
        let decoded = try JSONDecoder().decode(DownloadedIPA.self, from: JSONEncoder().encode(old))
        precondition(decoded.stamp?.generation == nil)
        precondition(decoded.issue(in: facts) == "文件已变化")
        precondition(decoded.verifiedStamp(in: facts) == nil)
        try Data("replace".utf8).write(to: files[1], options: .atomic)
        var fresh = selected
        let changed = await selected.checkedFacts()
        precondition(fresh.discardChanged(changed) && !fresh.files.contains(files[1]))
        print("PASS  Legacy history still loads and genuine post-save replacement is rejected")
    }

    static func legacyRewriteRegression(root: URL) async throws {
        let url = root.appendingPathComponent("legacy.ipa").standardizedFileURL
        let date = Date(timeIntervalSince1970: 1750000000)
        try Data("ABCD".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let saved = try Core.fileStamp(url)!
        var legacy = saved
        legacy.generation = nil
        let entry = DownloadedIPA(url: url, appName: "Legacy", stamp: legacy)
        let before = await entry.verifiedFile()
        precondition(before.stamp == saved)
        try await Task.sleep(for: .milliseconds(20))
        let file = try FileHandle(forWritingTo: url)
        try file.write(contentsOf: Data("EFGH".utf8))
        try file.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let facts = [url: IPAFileFact.read(url)]
        var current = facts[url]!.stamp!
        precondition(legacy.matchesRegularFile(current))
        let after = await entry.verifiedFile()
        precondition(after.stamp == nil && after.issue == "文件已变化")
        precondition(entry.verifiedStamp(in: facts) == nil)
        current.generation = nil
        precondition(!entry.matchesDownload(current))
        precondition(!DownloadedIPA(url: url, appName: "New", stamp: saved).matchesDownload(current))
        let confirmed = DownloadedIPA(url: url, appName: "Confirmed", stamp: facts[url]?.stamp)
        precondition(confirmed.verifiedStamp(in: facts) != nil)
        print("PASS  Legacy equal-length edits with restored mtime require reconfirmation before sharing or trash")
    }

    static func copyConflictRegression(root: URL) throws {
        let fm = FileManager.default
        let payload = Data("completed".utf8), other = Data("external".utf8)
        let source = root.appendingPathComponent("copy-stage.ipa")
        try payload.write(to: source)
        for existing in [false, true] {
            let url = root.appendingPathComponent("destination-\(existing).ipa")
            if existing { try Data("old".utf8).write(to: url) }
            let target = try Core.OutputTarget(url)
            var copied: URL?
            do {
                try target.copyAcrossVolumes(source) { from, local in
                    copied = local
                    try fm.copyItem(at: from, to: local)
                    try other.write(to: url, options: .atomic)
                }
                preconditionFailure("overwrote a changed destination")
            } catch is DeskError {}
            precondition(!fm.fileExists(atPath: copied!.path))
            precondition(try! Data(contentsOf: source) == payload)
            precondition(try! Data(contentsOf: url) == other)
        }
        let retry = root.appendingPathComponent("retry.ipa")
        try other.write(to: retry)
        try Core.OutputTarget(retry).copyAcrossVolumes(source)
        precondition(!fm.fileExists(atPath: source.path))
        precondition(try! Data(contentsOf: retry) == payload)
        precondition(try! Core.fileStamp(retry)!.mode & 0o777 == 0o600)
        print("PASS  Cross-volume copy detects changed and newly created targets, cleans staging and permits retry")
    }

    static func offlineCleanupRegression(root: URL) throws {
        let fm = FileManager.default
        let parent = root.appendingPathComponent("volume")
        let away = root.appendingPathComponent("unmounted")
        let jobs = root.appendingPathComponent("records")
        try Core.privateDirectory(parent)
        let account = UUID()
        let stage = try WorkStage.create(beside: parent.appendingPathComponent("app.ipa"), root: jobs, accountID: account)
        let active = try WorkStage.create(beside: root.appendingPathComponent("busy.ipa"), root: jobs)
        try Data("partial".utf8).write(to: stage.ipa)
        try fm.moveItem(at: parent, to: away)
        do {
            try WorkStage.removeAccountJobs(account, root: jobs)
            preconditionFailure("lost offline job")
        } catch is DeskError {}
        precondition(fm.fileExists(atPath: stage.registry.path))
        try Core.privateDirectory(parent)
        let abandoned = try WorkStage.create(beside: root.appendingPathComponent("old.ipa"), root: jobs)
        try Core.writeJSON(["id": abandoned.id.uuidString, "path": abandoned.directory.path,
                            "pid": Int32(99999999)], to: abandoned.registry)
        do {
            try WorkStage.recover(root: jobs)
            preconditionFailure("accepted a different parent directory")
        } catch is DeskError {}
        precondition(fm.fileExists(atPath: stage.registry.path) && !fm.fileExists(atPath: abandoned.directory.path))
        try fm.removeItem(at: parent)
        try fm.moveItem(at: away, to: parent)
        try WorkStage.recover(root: jobs)
        precondition(!fm.fileExists(atPath: stage.registry.path) && !fm.fileExists(atPath: stage.directory.path))
        precondition(fm.fileExists(atPath: active.directory.path))
        try active.cleanup()
        try active.cleanup()
        print("PASS  Offline jobs survive remount, skip active jobs and do not block recovery of other volumes")
    }

    @MainActor static func batchTrashRegression(root: URL) async throws {
        let manager = FileManager.default
        enum Change: CaseIterable {
            case attributes, reversed, beforeMove, replaced, rewritten, mode, noGeneration, missing
        }
        for change in Change.allCases {
            let dir = root.appendingPathComponent(UUID().uuidString).standardizedFileURL
            let moved = dir.appendingPathComponent("moved")
            try manager.createDirectory(at: moved, withIntermediateDirectories: true)
            var files = ["Sample.ipa", "Sample.decrypted.ipa"].map { dir.appendingPathComponent($0) }
            if change == .reversed { files.reverse() }
            let first = files[0], second = files[1]
            let base = Date(timeIntervalSince1970: 1700000000)
            var selection = IPASelection()
            for file in files {
                try Data("ABCD".utf8).write(to: file)
                try manager.setAttributes([.posixPermissions: 0o600, .modificationDate: base], ofItemAtPath: file.path)
                selection.add(file, stamp: try Core.fileStamp(file)!)
            }
            var expected = selection.expected
            if change == .noGeneration { expected[second.path]?.generation = nil }
            func touchMetadata() throws {
                usleep(5000)
                guard setxattr(second.path, "local.unfairplay.metadata", "tag", 3, 0, 0) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                let after = try Core.fileStamp(second)!
                precondition(after != expected[second.path] && after.matchesRegularFile(expected[second.path]!))
            }
            if change == .beforeMove { try touchMetadata() }
            let job = Runner()
            let result = await job.trashFiles(files, expected: expected) { url in
                try manager.moveItem(at: url, to: moved.appendingPathComponent(url.lastPathComponent))
                guard url == first else { return }
                switch change {
                case .attributes, .reversed, .noGeneration:
                    try touchMetadata()
                case .beforeMove: break
                case .replaced:
                    try Data("ABCD".utf8).write(to: second, options: .atomic)
                    try manager.setAttributes([.posixPermissions: 0o600, .modificationDate: base], ofItemAtPath: second.path)
                case .rewritten:
                    usleep(5000)
                    let handle = try FileHandle(forWritingTo: second)
                    try handle.write(contentsOf: Data("EFGH".utf8))
                    try handle.close()
                    try manager.setAttributes([.modificationDate: base], ofItemAtPath: second.path)
                    let after = try Core.fileStamp(second)!
                    precondition(after.matchesRegularFile(expected[second.path]!))
                case .mode:
                    try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: second.path)
                case .missing:
                    try manager.moveItem(at: second, to: dir.appendingPathComponent("elsewhere.ipa"))
                }
            }
            let outcome = try result.get()
            let both = (change == .attributes || change == .reversed || change == .beforeMove) && expected[second.path]?.generation != nil
            precondition(outcome.removed == (both ? Set(files.map(\.path)) : [first.path]), "\(change)")
            precondition(outcome.failures.count == (both ? 0 : 1), "\(change)")
            precondition(manager.fileExists(atPath: moved.appendingPathComponent(second.lastPathComponent).path) == both)
            precondition(manager.fileExists(atPath: second.path) == (!both && change != .missing))
            if !both {
                let msg = Core.trashFailureMessage(moved: outcome.removed.count, failures: outcome.failures)
                precondition(msg.contains("已移到废纸篓 1 份，未移走 1 份") && msg.contains(second.lastPathComponent))
            }
            print("PASS  Batch trash \(change) moved \(outcome.removed.count), skipped \(outcome.failures.count)")
        }
    }

    @MainActor static func downloadMetadataRegression(root: URL) async throws {
        let url = root.appendingPathComponent("download.ipa").standardizedFileURL
        let bytes = Data("same length".utf8)
        try bytes.write(to: url)
        let original = try Core.fileStamp(url)!
        let saved = DownloadedIPA(url: url, appName: "Example", stamp: original)
        let entry = try JSONDecoder().decode(DownloadedIPA.self, from: JSONEncoder().encode(saved))
        func updateAttribute(_ value: String) throws {
            let result = value.withCString {
                setxattr(url.path, "local.unfairplay.desktop.test", $0, value.utf8.count, 0, 0)
            }
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try await Task.sleep(for: .milliseconds(15))
        try updateAttribute("first")
        let facts = [url: IPAFileFact.read(url)]
        let current = try Core.fileStamp(url)!
        let hasGeneration = original.generation != nil && current.generation != nil
        precondition(original != current && entry.matchesDownload(current) == hasGeneration)
        let action = await entry.verifiedFile()
        if hasGeneration {
            precondition(entry.issue(in: facts) == nil && entry.verifiedStamp(in: facts) == current)
            precondition(action.issue == nil && action.stamp == current)
        } else {
            precondition(entry.issue(in: facts) == "文件已变化" && entry.verifiedStamp(in: facts) == nil)
            precondition(action.issue == "文件已变化" && action.stamp == nil)
        }
        precondition(DownloadedIPA(url: url, appName: "Legacy").issue(in: facts) != nil)
        try await Task.sleep(for: .milliseconds(15))
        try updateAttribute("second")
        let outcome = Core.recycleIPAs([url], expected: [entry.id: current]) { _ in
            preconditionFailure("A post-confirmation change must stop removal")
        }
        precondition(outcome.failures.count == 1)
        let rechecked = await entry.check()
        precondition((rechecked == nil) == hasGeneration)
        let replacement = Core.FileStamp(device: original.device, inode: original.inode + 1, size: original.size,
            mode: original.mode, modifiedSeconds: original.modifiedSeconds, modifiedNanos: original.modifiedNanos,
            changedSeconds: original.changedSeconds, changedNanos: original.changedNanos)
        precondition(!entry.matchesDownload(replacement))
        try await Task.sleep(for: .milliseconds(15))
        try Data("DIFF LENGTH".utf8).write(to: url)
        let edited = await entry.verifiedFile()
        precondition(edited.stamp == nil && edited.issue == "文件已变化")
        try bytes.write(to: url, options: .atomic)
        let replaced = await entry.check()
        precondition(replaced == "文件已变化")
        print("PASS  AirDrop preflight tolerates extended attributes, rejects edits and replacements, keeps strict removal")
    }

    @MainActor static func regression162(root: URL, session: URL, id: UUID) async throws {
        let manager = FileManager.default
        let first = root.appendingPathComponent("first.ipa").standardizedFileURL
        let second = root.appendingPathComponent("second.ipa").standardizedFileURL
        try Data("original".utf8).write(to: first)
        try Data("unchanged".utf8).write(to: second)
        let stamp = try Core.fileStamp(first)!
        var selected = IPASelection()
        selected.add(first, stamp: stamp)
        selected.add(second, stamp: try Core.fileStamp(second)!)
        let snapshot = selected
        let before = await selected.checkedFacts()
        precondition(!selected.discardChanged(before))
        try Data("replacement".utf8).write(to: first, options: .atomic)
        let newStamp = try Core.fileStamp(first)!
        precondition(!selected.add(first, stamp: newStamp) && selected.stamps[first] == stamp)
        let changed = await selected.checkedFacts()
        precondition(selected.discardChanged(changed) && selected.files == [second])
        var moved = [URL]()
        let job = Runner()
        for (files, status) in [([first], "失败"), ([first, second], "部分完成"), ([second], "成功")] {
            moved = []
            let result = await job.trashFiles(files, expected: snapshot.expected, move: { moved.append($0) })
            let outcome = try result.get()
            precondition(moved == files.filter { $0 == second })
            precondition(outcome.removed.count == moved.count)
            precondition(job.diagnosticReport(detail: "").contains("结果  " + status))
        }
        precondition(selected.add(first, stamp: newStamp) && selected.stamps[first] == newStamp)
        let duringScan = IPAFolderScan(folder: root, revision: 1, additionalFiles: [], selection: selected.files)
        var observations = 0
        await duringScan.updateStatuses(for: [first], cache: { [:] }, apply: { _ in }, observed: { facts in
            observations += 1
            selected.discardChanged(facts)
        }, read: { _, _ in
            try! Data("changed during scan".utf8).write(to: first, options: .atomic)
            return [:]
        })
        precondition(observations == 2 && selected.files == [second])
        print("PASS  Selection invalidation during rescan and replacement checks around confirmation")
        print("PASS  Complete, partial and failed trash results agree with diagnostics")

        let blocked = root.appendingPathComponent("blocked.ipa")
        try Data("demo".utf8).write(to: blocked)
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.path)
        let probe = IPAImportQueue.Batch.inspect([first, blocked, second], requested: 3)
        if getuid() != 0 {
            precondition(IPAFileFact.readable(blocked) == .denied)
            precondition(probe.items.map { $0.0 } == [first, second])
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: blocked.path)
        var queue = IPAImportQueue()
        let dropOne = queue.begin(), dropTwo = queue.begin()
        precondition(queue.finish(dropTwo, .inspect([second], requested: 1)).isEmpty)
        let sequence = queue.finish(dropOne, .inspect([first], requested: 1))
        precondition(sequence.flatMap(\.items).map { $0.0 } == [first, second])
        let abandoned = queue.begin()
        queue = IPAImportQueue()
        precondition(queue.finish(abandoned, probe).isEmpty && !queue.pending)
        print("PASS  Read permission, drag order and discarded late callbacks")

        var slow: CheckedContinuation<[URL: IPAFileFact], Never>?
        var calls = 0
        let monitor = IPAReferenceMonitor { _ in
            calls += 1
            if calls == 1 { return await withCheckedContinuation { slow = $0 } }
            return [first: .regular(newStamp)]
        }
        var published: [IPAFileFact] = []
        let subscription = monitor.$facts.sink { facts in
            if let fact = facts[first] { published.append(fact) }
        }
        monitor.refresh([first])
        for _ in 0..<1000 where slow == nil { await Task.yield() }
        precondition(slow != nil)
        monitor.refresh([first])
        slow?.resume(returning: [first: .missing])
        for _ in 0..<1000 where calls < 2 { await Task.yield() }
        precondition(published == [.regular(newStamp)])
        subscription.cancel()
        print("PASS  A queued refresh suppresses stale missing-file snapshots")

        let unknown = try JSONDecoder().decode(IPAMetadata.self, from: Data(#"{"path":"example.ipa","status":"unknown"}"#.utf8))
        let known = try JSONDecoder().decode(IPAMetadata.self, from: Data(#"{"path":"example.ipa","status":"clear"}"#.utf8))
        var cache: [URL: IPAStatusEntry] = [:]
        let saved = IPAStatusEntry(stamp: try Core.fileStamp(first)!, metadata: known, icon: nil)
        for index in 0..<10 {
            let folder = root.appendingPathComponent("folder-\(index)", isDirectory: true).standardizedFileURL
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("sample.ipa").standardizedFileURL
            try Data("sample".utf8).write(to: file)
            let item = IPAStatusEntry(stamp: try Core.fileStamp(file)!, metadata: unknown, icon: nil)
            let scan = IPAFolderScan(folder: folder, revision: index, additionalFiles: [], selection: [])
            await scan.run(cache: { cache }, listed: { _ in }, apply: { cache = $0 }, read: { _, _ in [file: item] })
            precondition(cache.count == 1 && cache[file]?.status == .unknown)
            if index == 9 {
                cache[first] = saved
                var inspections = 0
                await scan.updateStatuses(for: [first, file], cache: { cache }, apply: { cache = $0 }, retryUnknown: true,
                                          read: { _, base in
                    precondition(base[file] == nil && base[first]?.status == .clear)
                    inspections += 1
                    return [file: saved.saved(at: file, stamp: item.stamp)]
                })
                precondition(inspections == 1 && cache[file]?.status == .clear)
                let missing = IPAFolderScan(folder: folder.appendingPathComponent("absent"), revision: 1,
                                            additionalFiles: [], selection: [])
                await missing.run(cache: { cache }, listed: { _ in }, apply: { cache = $0 })
                precondition(cache.count == 2)
                try manager.removeItem(at: file)
                await scan.run(cache: { cache }, listed: { _ in }, apply: { cache = $0 })
                precondition(cache.isEmpty)
            }
        }
        print("PASS  Ten directory changes, empty listing, failed listing and forced unknown inspection")

        let marker = "ONLY_DEMO_TEXT"
        for input in ["Authorization: Bearer " + marker, "Cookie: A=1; B=" + marker,
                      "/Users/example/Downloads password=\"" + marker + "\"",
                      "Request HTTPS://example.org/subpath?code=" + marker,
                      #"\/Users\/example\/Documents\/"# + marker + ".ipa",
                      "/Users/example/Documents/My " + marker + ".ipa: read failed",
                      "/Volumes/archive/" + marker + ".ipa: permission denied",
                      #"{"Authorization":"Bearer "# + marker + #""}"#] {
            var diagnostic = TaskDiagnostic(title: "test", tool: "desktop")
            diagnostic.stage(input)
            let copy = TaskDiagnostic.safeDetail(input)
            let export = diagnostic.report(detail: input, output: "log " + input, secrets: [])
            precondition(!copy.contains(marker) && !export.contains(marker), "Unredacted sample \(input)")
            if input.contains("permission denied") {
                precondition(copy.contains("permission denied") && export.contains("permission denied"))
            }
        }
        print("PASS  Header, cookie, URL and escaped path redaction in copy, stage, error and output")

        let progress = Runner()
        for stage in [#"{"phase":"stage","message":"正在准备"}"#,
                      #"{"phase":"stage","message":"正在准备","completed":0,"total":0}"#] {
            progress.append(stage + "\n")
            progress.append("52%\r")
            precondition(progress.percentage == "52%")
            progress.append(stage + "\n61%\r")
            precondition(progress.percentage == "61%")
            progress.append("downloading 7")
            progress.append("3%\r")
            precondition(progress.percentage == "73%")
        }
        progress.append(#"{"phase":"download","message":"下载","completed":72,"total":100}"# + "\n")
        for text in ["中断，正在续传", "正在连接服务器"] {
            progress.append("{\"phase\":\"stage\",\"message\":\"\(text)\"}\n")
            precondition(progress.awaitingResume && progress.percentage == "72%")
        }
        progress.append(#"{"phase":"stage","message":"正在整理"}"# + "\n")
        precondition(!progress.awaitingResume && progress.percentage == nil)
        print("PASS  Mixed progress, reconnect and post-processing")

        var components = ComponentStatus()
        components.finish(success: true)
        components.finish(success: false, hint: "offline")
        precondition(components.failed && !components.ready && components.detail == "offline" && components.lastSuccess != nil)
        components.finish(success: true)
        precondition(components.ready && !components.failed && components.detail == nil)
        let oldSession = Core.sessionStamp(accountID: id, root: root)
        try Data("replacement".utf8).write(to: session, options: .atomic)
        precondition(oldSession != nil && Core.sessionStamp(accountID: id, root: root) != oldSession)
        print("PASS  Component state invalidation and changed local session identity")

        let catalog = DownloadCatalog()
        catalog.versions = [CatalogHistoryVersion(id: "123", version: "1.0", date: "")]
        precondition(catalog.applyVersion("000123") && catalog.filteredVersions("000123").first?.id == catalog.selectedVersion)
        precondition(catalog.filteredVersions("23").count == 1)
        let updates = UpdateChecker(fetch: { _ in throw URLError(.cancelled) })
        await updates.check(manual: true)
        precondition(!updates.checking && !updates.confirmedCurrent && updates.statusText.contains("取消"))
        var releaseTag = "v1.6.2"
        let check = UpdateChecker(fetch: { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("{\"tag_name\":\"\(releaseTag)\",\"draft\":false,\"prerelease\":false}".utf8), response)
        }, versionProvider: { "1.6.2" })
        await check.check(manual: true)
        precondition(check.confirmedCurrent && check.statusText.contains("最新"))
        releaseTag = "invalid"
        await check.check(manual: true)
        precondition(!check.confirmedCurrent && !check.statusText.contains("最新"))
        print("PASS  Leading-zero version lookup and confirmed, cancelled and malformed update responses")

        var query = SearchQuery()
        for cleared in ["", "  "] {
            query.edit("Example")
            query.submitted = query.term
            query.edit("Other")
            precondition(query.editing && query.submitted == "Example")
            query.edit(cleared)
            precondition(!query.editing && query.submitted.isEmpty && query.term.isEmpty)
        }
        print("PASS  Search edits, keyboard clearing and whitespace reset")

        // Single-file context-menu trash replacement guard (before and after confirmation)
        let singleTrashFile = root.appendingPathComponent("single-context-trash.ipa").standardizedFileURL
        try Data("AAA".utf8).write(to: singleTrashFile)
        let displayedStampA = try Core.fileStamp(singleTrashFile)!
        let metaA = try JSONDecoder().decode(IPAMetadata.self, from: Data(#"{"path":"single-context-trash.ipa","status":"encrypted","name":"AppA","version":"1.0","bytes":3}"#.utf8))
        let cachedEntryA = IPAStatusEntry(stamp: displayedStampA, metadata: metaA, icon: nil)
        precondition(Core.verifiedSingleTrashStamp(for: singleTrashFile, displayed: nil) == nil)
        precondition(Core.verifiedSingleTrashStamp(for: singleTrashFile, displayed: displayedStampA) != nil)
        try Data("BBBBBB".utf8).write(to: singleTrashFile, options: .atomic)
        let replacedStampB = try Core.fileStamp(singleTrashFile)!
        precondition(Core.verifiedSingleTrashStamp(for: singleTrashFile, displayed: displayedStampA) == nil)
        precondition(!cachedEntryA.matchesPinned(replacedStampB) && cachedEntryA.matchesPinned(displayedStampA))
        let postConfirmRunner = Runner(verify: {})
        var trashedPaths: [URL] = []
        let postConfirmOutcome = try await postConfirmRunner.trashFiles([singleTrashFile], expected: [singleTrashFile.path: displayedStampA], move: { trashedPaths.append($0) }).get()
        precondition(trashedPaths.isEmpty && postConfirmOutcome.removed.isEmpty && postConfirmOutcome.failures.count == 1)
        print("PASS  Single-file context-menu trash rejects pre-confirm and post-confirm file replacement")

        // Immediate SaveDestinationPlan snapshot prevents overwriting files created during async input checks
        let saveInput = root.appendingPathComponent("save-plan-input.ipa")
        let saveStage = root.appendingPathComponent("save-plan-stage.ipa")
        let saveDest = root.appendingPathComponent("save-plan-new.decrypted.ipa")
        let saveRetryDest = root.appendingPathComponent("save-plan-retry.decrypted.ipa")
        try Data("original-input".utf8).write(to: saveInput)
        try Data("processed-result".utf8).write(to: saveStage)
        do {
            _ = try Core.SaveDestinationPlan.captureSingleSave(saveInput, protecting: saveInput)
            preconditionFailure("accepted aliasing single-save target")
        } catch is DeskError {}
        let capturedPlan = try Core.SaveDestinationPlan.captureSingleSave(saveDest, protecting: saveInput)
        // Simulate external sync daemon creating saveDest while input inspection / decryption runs
        try Data("external-synced-file".utf8).write(to: saveDest)
        guard case .singleTarget(let pinnedTarget) = capturedPlan else { preconditionFailure("expected singleTarget") }
        do {
            try pinnedTarget.commit(saveStage, protecting: saveInput)
            preconditionFailure("overwrote file created after Save panel confirmation")
        } catch is DeskError {}
        precondition(try! Data(contentsOf: saveDest) == Data("external-synced-file".utf8))
        precondition(try! Data(contentsOf: saveStage) == Data("processed-result".utf8))
        try Core.OutputTarget(saveRetryDest).commit(saveStage, protecting: saveInput)
        precondition(try! Data(contentsOf: saveRetryDest) == Data("processed-result".utf8))
        print("PASS  Immediate single-file OutputTarget snapshot protects files created after Save panel confirmation")

        // Per-account purchaseStatus isolation across late download callbacks
        let accountOne = UUID(), accountTwo = UUID()
        let isolatedCatalog = DownloadCatalog()
        isolatedCatalog.changeAccount(accountOne)
        isolatedCatalog.changeAccount(accountTwo)
        isolatedCatalog.recordPurchaseStatus(.unowned, for: "999", accountID: accountOne)
        precondition(isolatedCatalog.purchaseStatus(for: "999", accountID: accountTwo) == nil && isolatedCatalog.purchaseStatus["999"] == nil)
        isolatedCatalog.recordPurchaseStatus(.owned, for: "888", accountID: accountOne)
        precondition(isolatedCatalog.purchaseStatus(for: "888", accountID: accountTwo) == nil && isolatedCatalog.purchaseStatus["888"] == nil)
        isolatedCatalog.changeAccount(accountOne)
        precondition(isolatedCatalog.purchaseStatus(for: "999", accountID: accountOne) == .unowned && isolatedCatalog.purchaseStatus["999"] == .unowned)
        precondition(isolatedCatalog.purchaseStatus(for: "888", accountID: accountOne) == .owned && isolatedCatalog.purchaseStatus["888"] == .owned)
        print("PASS  Late download purchase status callbacks stay isolated to the initiating account")
    }
}
