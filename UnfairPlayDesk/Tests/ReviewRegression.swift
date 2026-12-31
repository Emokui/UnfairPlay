import Foundation
import Combine
import Darwin
import os

extension DesktopRegression {
    @MainActor static func reviewRegression(root: URL) async throws {
        try Core.privateDirectory(root)
        try await ownershipAndRecovery(root.appendingPathComponent("ownership"))
        try ownershipScaleRegression(root.appendingPathComponent("profiles"))
        try publicationRegression(root.appendingPathComponent("publication"))
        try await transactionRegression(root.appendingPathComponent("transaction"))
        try await alertRegression()
        try await scanRegression()
    }

    @MainActor private static func ownershipAndRecovery(_ root: URL) async throws {
        let fm = FileManager.default
        let a = UUID(), b = UUID(), c = UUID()
        let profiles = [a, b, c].map { Profile(id: $0, name: "Test") }
        let reports = root.appendingPathComponent("Reports")
        try Core.privateDirectory(reports)
        try JSONEncoder().encode(profiles).write(to: root.appendingPathComponent("profiles.json"))
        func sample(_ id: UUID) -> URL { root.appendingPathComponent("Models/\(id.uuidString)/test.bin") }
        for id in [a, b, c] {
            try Core.privateDirectory(sample(id).deletingLastPathComponent())
            try Data((id == c ? "other" : "shared").utf8).write(to: sample(id))
        }
        let digest = try Core.modelHashes(in: sample(a).deletingLastPathComponent()).first!
        let legacy = reports.appendingPathComponent("old.json")
        try Core.writeJSON(["oracle": ["model_sha256": digest]], to: legacy)
        let original = try Data(contentsOf: legacy)
        let oldFolder = root.appendingPathComponent("before")
        let newFolder = root.appendingPathComponent("after")
        try Core.privateDirectory(oldFolder)
        let stage = try WorkStage.create(beside: oldFolder.appendingPathComponent("output.ipa"), root: root, accountID: c)
        try fm.moveItem(at: oldFolder, to: newFolder)
        do { try stage.cleanup(); preconditionFailure("unavailable folder") } catch is DeskError {}
        let store = Store(root: root, modelTool: URL(fileURLWithPath: "/nonexistent"))
        for _ in 0..<300 where store.organizingReports || store.error == nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!store.organizingReports && store.storageReady && store.error != nil)
        let registry = root.appendingPathComponent("ambiguous-report-models.json")
        precondition(try! JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: registry)).contains(digest))
        var reads: [URL: Int] = [:]
        try Core.reviewLegacyReports(for: [a,b,c], root: root) { dir in
            reads[dir, default: 0] += 1
            return try Core.modelHashes(in: dir)
        }
        precondition(reads.count == 3 && reads.values.allSatisfy { $0 == 1 })
        try Data("replacement".utf8).write(to: sample(a), options: .atomic)
        try Core.removeAccountData(b, root: root)
        try Core.reviewLegacyReports(for: [a,c], root: root)
        precondition(try! Data(contentsOf: legacy) == original)
        print("PASS  01/10 Independent startup recovery, one read per profile and retained ambiguous report")

        let incoming = root.appendingPathComponent("incoming")
        try Core.privateDirectory(incoming)
        let other = try Core.modelHashes(in: sample(c).deletingLastPathComponent()).first!
        try Data("other".utf8).write(to: incoming.appendingPathComponent("test.bin"))
        let second = reports.appendingPathComponent("another.json")
        try Core.writeJSON(["oracle": ["model_sha256": other]], to: second)
        try Core.reviewLegacyReports(for: [], root: root, incoming: (a, incoming))
        try Core.associateLegacyReports(c, root: root)
        precondition(fm.fileExists(atPath: second.path))
        print("PASS  01 Incoming conflicts persisted before any file is changed")

        try Core.privateDirectory(oldFolder)
        let record = try WorkStage.unresolved(for: c, root: root).first!
        for (id, folder) in [(a,newFolder), (c,oldFolder)] {
            do { try WorkStage.resolve(record, account: id, root: root, action: .locate(folder)); preconditionFailure() }
            catch is DeskError {}
        }
        let marker = newFolder.appendingPathComponent(stage.directory.lastPathComponent).appendingPathComponent(".desk-job")
        let moved = marker.deletingLastPathComponent()
        let hidden = newFolder.appendingPathComponent("moved-job")
        try fm.moveItem(at: moved, to: hidden)
        do { try WorkStage.resolve(record, account: c, root: root, action: .locate(newFolder)); preconditionFailure() }
        catch is DeskError {}
        precondition(fm.fileExists(atPath: stage.registry.path))
        try fm.moveItem(at: hidden, to: moved)
        try Data("unrelated".utf8).write(to: marker)
        do { try WorkStage.resolve(record, account: c, root: root, action: .locate(newFolder)); preconditionFailure() }
        catch is DeskError {}
        try Data(stage.id.uuidString.utf8).write(to: marker)
        // A restarted app sees the dead worker's persisted record, not an in-memory pending flag.
        var onDisk = try JSONSerialization.jsonObject(with: Data(contentsOf: stage.registry)) as! [String: Any]
        onDisk["pid"] = Int32.max
        try Core.writeJSON(onDisk, to: stage.registry)
        do { try WorkStage.resolve(record, account: c, root: root, action: .locate(newFolder)); preconditionFailure() }
        catch is DeskError {}
        let reopened = try WorkStage.unresolved(for: c, root: root).first!
        try WorkStage.resolve(reopened, account: c, root: root, action: .locate(newFolder))
        precondition(!fm.fileExists(atPath: stage.registry.path) && !fm.fileExists(atPath: marker.path))
        let lost = try WorkStage.create(beside: oldFolder.appendingPathComponent("sample.ipa"),root: root,accountID: c)
        try fm.removeItem(at: oldFolder)
        do { try lost.cleanup(); preconditionFailure() } catch is DeskError {}
        let missing = try WorkStage.unresolved(for: c, root: root).first!
        try WorkStage.resolve(missing, account: c, root: root, action: .forgetMissing)
        try Core.removeAccountData(c, root: root)
        precondition(try! WorkStage.unresolved(for: c, root: root).isEmpty)
        precondition(fm.fileExists(atPath: second.path))
        print("PASS  07 Relocate and forget missing jobs, reject wrong directory, account and marker")
    }

    private static func ownershipScaleRegression(_ root: URL) throws {
        let reports = root.appendingPathComponent("Reports")
        try Core.privateDirectory(reports)
        let report = reports.appendingPathComponent("unassigned.json")
        try Core.writeJSON(["oracle": ["model_sha256": "unmatched"]], to: report)
        let original = try Data(contentsOf: report)
        var ids = Set<UUID>()
        for count in [8, 16, 32] {
            while ids.count < count {
                let id = UUID()
                ids.insert(id)
                let directory = root.appendingPathComponent("Models/\(id.uuidString)")
                try Core.privateDirectory(directory)
                try Data(repeating: UInt8(ids.count), count: 1 << 20).write(to: directory.appendingPathComponent("fixture.bin"))
            }
            var reads: [URL: Int] = [:]
            try Core.reviewLegacyReports(for: ids, root: root) { directory in
                reads[directory, default: 0] += 1
                return try Core.modelHashes(in: directory)
            }
            precondition(reads.count == count && reads.values.allSatisfy { $0 == 1 })
            precondition(try! Data(contentsOf: report) == original)
        }
        print("PASS  10 Exactly 8, 16 and 32 model reads for 8, 16 and 32 profiles with one unresolved report")
    }

    private static func publicationRegression(_ root: URL) throws {
        try Core.privateDirectory(root)
        let temp = root.appendingPathComponent("stage.ipa")
        let output = root.appendingPathComponent("published.ipa")
        for across in [false, true] {
            try Data("download".utf8).write(to: temp)
            let target = try Core.OutputTarget(output)
            let publication = try across ? target.copyAcrossVolumes(temp) : target.publishFile(temp)
            let before = publication.verifiedStamp()!
            try Data("external".utf8).write(to: output, options: .atomic)
            precondition(publication.verifiedStamp() == nil)
            let entry = DownloadedIPA(url: output, appName: "Demo", stamp: before)
            let facts = [output.standardizedFileURL: IPAFileFact.read(output)]
            precondition(entry.verifiedStamp(in: facts) == nil)
            let outcome = Core.recycleIPAs([output], expected: [entry.id: before]) { _ in preconditionFailure("replacement moved") }
            precondition(outcome.removed.isEmpty && outcome.failures.count == 1)
        }
        print("PASS  02 Pin actual saved inode for direct and copied files before history and trash")

        for change in ["attribute", "rewritten", "permissions", "noVersion"] {
            let file = root.appendingPathComponent(change == "noVersion" ? "strict.json" : "confirmed.ipa")
            let fm = FileManager.default
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            try Data("stored".utf8).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600, .modificationDate: date], ofItemAtPath: file.path)
            let target = try Core.OutputTarget(file)
            try Data("result".utf8).write(to: temp)
            switch change {
            case "rewritten":
                let writer = try FileHandle(forWritingTo: file)
                try writer.write(contentsOf: Data("edited".utf8))
                try writer.close()
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            case "permissions":
                try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            default:
                precondition(setxattr(file.path, "local.unfairplay.confirm", "t", 1, 0, 0) == 0)
            }
            let actual = try Core.fileStamp(file)
            precondition(actual != target.original)
            let allowed = change == "attribute" && actual?.generation != nil && target.original?.generation != nil
            do {
                try target.commit(temp)
                precondition(allowed && (try! Data(contentsOf: file)) == Data("result".utf8))
            } catch is DeskError {
                precondition(!allowed && (try! Data(contentsOf: temp)) == Data("result".utf8))
                precondition((try! Data(contentsOf: file)) == Data((change == "rewritten" ? "edited" : "stored").utf8))
            }
        }
        print("PASS  02 Allow verified metadata drift only, reject in-place edits, mode changes and unversioned drift")

        let long = String(repeating: "超长版本", count: 260)
        let name = DownloadedIPA.filename(for: long, noUpdate: true, version: long)
        precondition(name.utf8.count < 255 && name.hasSuffix("_no-update.ipa"))
        let first = try DownloadedIPA.unusedTarget(named: name, in: root)
        try Data("keep this".utf8).write(to: temp)
        let fallback = DownloadedIPA.finalTarget(initial: first, suggestedName: "other.ipa") { _,_ in
            throw POSIXError(.ENAMETOOLONG)
        }
        try Data("occupied".utf8).write(to: first.url)
        do { try fallback.commit(temp); preconditionFailure("overwrote another file") } catch is DeskError {}
        precondition(try! Data(contentsOf: temp) == Data("keep this".utf8))
        let retry = try Core.OutputTarget(root.appendingPathComponent("alternate.ipa")).publishFile(temp)
        precondition(retry.verifiedStamp() != nil)
        print("PASS  08 Multibyte name limit, lookup fallback, save conflict and retry with intact payload")
    }

    @MainActor private static func transactionRegression(_ root: URL) async throws {
        let store = Store(root: root, modelTool: URL(fileURLWithPath: "/nonexistent"))
        let profile = store.add("Alias", requestedAppleID: "alias@example.invalid")!
        let runner = Runner(verify: {})
        func attempt(_ outcome: String, cancel: Bool = false) async -> Bool {
            let program = """
            print -r -- '{"loginReady":"ABCDEFGHIJKLMNOPQRSTUVWXYZ","email":"actual@example.invalid","storeFront":"143462"}'
            read -r -t 5 reply || exit 3
            [[ "$reply" == "commit-ABCDEFGHIJKLMNOPQRSTUVWXYZ" ]] || exit 4
            print -r -- "received-approval"
            \(outcome)
            """
            return await withCheckedContinuation { continuation in
                runner.launch(URL(fileURLWithPath: "/bin/zsh"), ["-c", program], title: "Login",
                              bindLogin: store.loginBinding(profile.id)) {
                    continuation.resume(returning: $0)
                }
                if cancel {
                    Task { @MainActor in
                        for _ in 0..<200 where !runner.output.contains("received-approval") {
                            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                        }
                        runner.stop()
                    }
                }
            }
        }
        for cancel in [false, true] {
            let ok = await attempt(cancel ? "sleep 5" : "exit 7", cancel: cancel)
            let disk = try JSONDecoder().decode([Profile].self, from: Data(contentsOf: root.appendingPathComponent("profiles.json")))
            precondition(!ok && runner.output.contains("received-approval") && runner.cancelled == cancel)
            precondition(runner.confirmedLogin == nil && store.selectedProfile == profile && disk == [profile])
        }
        let unconfirmed = await attempt(#"print -r -- '{"success":true,"email":"actual@example.invalid"}'"#)
        precondition(!unconfirmed && runner.confirmedLogin == nil && store.selectedProfile == profile)
        let partial = await attempt(#"print -r -- '{"loginCommitted":true}'; exit 7"#)
        precondition(!partial && store.selectedProfile?.loginUncertain == true)
        precondition(store.selectedProfile?.appleID == "actual@example.invalid")
        let success = await attempt(#"print -r -- '{"loginCommitted":true}'; print -r -- '{"success":true,"email":"actual@example.invalid"}'"#)
        precondition(success && store.selectedProfile?.loginUncertain == nil && store.selectedProfile?.pendingLogin == nil)
        print("PASS  04 Commit failure, cancellation, cookie failure and successful retry")

        for changed in [false, true] {
            let dir = root.appendingPathComponent(UUID().uuidString)
            try Core.privateDirectory(dir)
            var original = profile
            original.pendingLogin = Profile.PendingLogin(previous: nil)
            try JSONEncoder().encode([original]).write(to: dir.appendingPathComponent("profiles.json"))
            if changed {
                let session = dir.appendingPathComponent("Sessions/\(profile.id.uuidString.lowercased())")
                try Core.privateDirectory(session)
                try Data("fixture".utf8).write(to: session.appendingPathComponent("session-v1.enc"))
            }
            let reopened = Store(root: dir, modelTool: URL(fileURLWithPath: "/nonexistent"))
            precondition(reopened.storageReady && reopened.selectedProfile?.pendingLogin == nil)
            precondition((reopened.selectedProfile?.loginUncertain == true) == changed)
            precondition(reopened.selectedProfile?.appleID == nil && reopened.selectedProfile?.requestedAppleID == profile.requestedAppleID)
        }
        print("PASS  04 Interrupted profile recovery with and without a changed session file")
    }

    @MainActor private static func alertRegression() async throws {
        let path = "/Users/example/工作：敏感项目/隐私.ipa: I/O error"
        let name = "测试用户田某"
        var task = TaskDiagnostic(title: "正在登录“\(name)”", tool: "ipatool")
        task.stage(path)
        let details = [path, "/Volumes/Drive/工作：敏感项目/隐私.ipa", "/Users/tmp/a: 敏感项目/隐私.ipa: read failed",
                       "open \"/Users/tmp/含 空格\n敏感项目/隐私.ipa\"", "/Volumes/Data/Foo\r\n敏感项目 隐私.ipa"]
        for detail in details {
            let message = name + " " + detail
            let report = task.report(detail: message, output: message, secrets: [name])
            for text in [report, TaskDiagnostic.safeDetail(message, secrets: [name])] {
                precondition(!text.contains("敏感项目") && !text.contains("隐私.ipa") && !text.contains(name))
            }
        }
        precondition(!TaskDiagnostic.safeDetail(path, secrets: ["Users"]).contains("敏感项目"))
        precondition(!task.report(detail: "", output: "", secrets: []).contains(name))
        print("PASS  06 Display names, full-width and ASCII colons in paths, copy and export")
        let worker = Runner(verify: {})
        let ok = await withCheckedContinuation { continuation in
            worker.launch(URL(fileURLWithPath: "/bin/echo"), ["PREVIOUS_FIXTURE"], title: "Previous") {
                continuation.resume(returning: $0)
            }
        }
        let previous = worker.alertDiagnostic("old")
        let fresh = AlertDiagnostic.independent("rename failed")
        worker.output = "NEW_FIXTURE"
        precondition(ok && previous.report.contains("PREVIOUS_FIXTURE") && !previous.report.contains("NEW_FIXTURE"))
        precondition(fresh.report.contains("rename failed") && fresh.report.contains("结果  失败"))
        precondition(!fresh.report.contains("PREVIOUS_FIXTURE") && !fresh.report.contains("结果  成功"))
        print("PASS  09 Independent failure has no prior output and alert snapshot stays stable")
    }

    @MainActor private static func scanRegression() async throws {
        for (text,status) in [("invalid",0), ("{}",0), (#"{"success":true}"#,0),
                              (#"{"success":false,"error":"no device service"}"#,0),
                              (#"{"success":true,"devices":[]}"#,7)] {
            guard case .failure = DeviceListResponse.parse(Data(text.utf8), status: Int32(status)) else { preconditionFailure() }
        }
        let empty = DeviceListResponse.parse(Data(#"{"success":true,"devices":[]}"#.utf8), status: 0)
        precondition(try! empty.get().isEmpty)
        print("PASS  11 Distinguish invalid device results from a successful empty scan")

        var calls = 0
        let scanner = DeviceScanner {
            calls += 1
            await Task.yield()
            return calls == 1 ? .failure(DeskError("fixture")) : empty
        }
        scanner.refresh()
        scanner.refresh()
        for _ in 0..<150 where scanner.refreshing { try await Task.sleep(for: .milliseconds(10)) }
        precondition(calls == 1 && scanner.errorMessage == "fixture" && !scanner.refreshing)
        scanner.refresh()
        scanner.refresh(afterChange: true)
        scanner.refresh(afterChange: true)
        for _ in 0..<150 where scanner.refreshing { try await Task.sleep(for: .milliseconds(10)) }
        precondition(calls == 3 && scanner.errorMessage == nil && !scanner.refreshing)
        print("PASS  12 Single in-flight scan, one queued follow-up after a device change")
        try await connectionRefreshRegression()
    }

    @MainActor private static func connectionRefreshRegression() async throws {
        precondition(DeviceUSBMonitor.isMobileProduct("iPhone"))
        precondition(DeviceUSBMonitor.isMobileProduct("iPad Pro"))
        precondition(!DeviceUSBMonitor.isMobileProduct("Apple Keyboard"))
        precondition(!DeviceUSBMonitor.isMobileProduct("USB Hub"))

        let changes = PassthroughSubject<Void, Never>()
        let events = changes.eraseToAnyPublisher()
        var count = 0
        var delayed: CheckedContinuation<Void, Never>?
        let scanner = DeviceScanner {
            count += 1
            if count == 3 {
                await withCheckedContinuation { delayed = $0 }
            }
            return .success([])
        }
        func waitForScans(_ expected: Int) async throws {
            for _ in 0..<250 where count < expected || scanner.refreshing {
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(count == expected && !scanner.refreshing)
        }

        changes.send()
        precondition(!scanner.hasScanned && count == 0)
        scanner.startMonitoring(events)
        scanner.startMonitoring(events)
        try await waitForScans(1)
        for _ in 0..<5 { scanner.startMonitoring(events) }
        precondition(!scanner.refreshing)
        print("PASS  Scan only on first device page visit, no rescan on returning")

        for _ in 0..<4 { changes.send() }
        try await waitForScans(2)
        scanner.startMonitoring(events)
        precondition(!scanner.refreshing)
        scanner.refresh()
        for _ in 0..<100 where delayed == nil { try await Task.sleep(for: .milliseconds(5)) }
        precondition(delayed != nil && scanner.refreshing)
        changes.send()
        changes.send()
        try await Task.sleep(for: .milliseconds(850))
        precondition(count == 3)
        delayed?.resume()
        delayed = nil
        try await waitForScans(4)
        scanner.refresh(afterChange: true)
        try await waitForScans(5)
        print("PASS  USB bursts merge, hotplug during manual refresh queues one follow-up, task completion still refreshes")

        var fallbackCount = 0
        let fallback = DeviceScanner {
            fallbackCount += 1
            return .failure(DeskError("offline"))
        }
        fallback.startMonitoring(nil)
        for _ in 0..<100 where fallback.refreshing { try await Task.sleep(for: .milliseconds(5)) }
        fallback.startMonitoring(nil)
        precondition(fallback.usbMonitoringUnavailable && fallbackCount == 1 && !fallback.refreshing)
        fallback.refresh()
        for _ in 0..<100 where fallback.refreshing { try await Task.sleep(for: .milliseconds(5)) }
        precondition(fallbackCount == 2 && !fallback.refreshing)
        print("PASS  Manual refresh remains available after a failed initial scan without USB monitoring")

        try await usbmuxAndFocusRecoveryRegression()
    }

    @MainActor private static func usbmuxAndFocusRecoveryRegression() async throws {
        // 1. Verify USBMuxEventStream handshake and Attached/Paired/Detached filtering over socketpair.
        var fds: [Int32] = [-1, -1]
        precondition(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let serverFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(serverFD) }

        let received = OSAllocatedUnfairLock(initialState: [String]())
        let stream = USBMuxEventStream(connectedFD: clientFD) { event in
            received.withLock { $0.append(event) }
        }
        defer { stream.stop() }

        let messageType = await Task.detached { () -> String? in
            var hdr = Data(count: 16)
            let hdrRead = hdr.withUnsafeMutableBytes { Darwin.read(serverFD, $0.baseAddress!, 16) }
            precondition(hdrRead == 16)
            let total = hdr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
            let ver = hdr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
            let kind = hdr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
            precondition(total > 16 && ver == 1 && kind == 8)
            let bodyLen = Int(total - 16)
            var body = Data(count: bodyLen)
            let bodyRead = body.withUnsafeMutableBytes { Darwin.read(serverFD, $0.baseAddress!, $0.count) }
            precondition(bodyRead == bodyLen)
            let plist = (try! PropertyListSerialization.propertyList(from: body, options: [], format: nil)) as! [String: Any]
            return plist["MessageType"] as? String
        }.value
        precondition(messageType == "Listen")

        func sendMux(_ dict: [String: Any]) throws {
            let body = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            var hdr = Data(count: 16)
            hdr.withUnsafeMutableBytes { raw in
                raw.storeBytes(of: UInt32(16 + body.count).littleEndian, toByteOffset: 0, as: UInt32.self)
                raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 4, as: UInt32.self)
                raw.storeBytes(of: UInt32(8).littleEndian, toByteOffset: 8, as: UInt32.self)
                raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 12, as: UInt32.self)
            }
            let packet = hdr + body
            let written = packet.withUnsafeBytes { Darwin.write(serverFD, $0.baseAddress!, $0.count) }
            precondition(written == packet.count)
        }

        try sendMux(["MessageType": "Result", "Number": 0])
        try await Task.sleep(for: .milliseconds(40))
        precondition(received.withLock { $0.isEmpty })

        try sendMux(["MessageType": "Attached", "DeviceID": 1])
        try sendMux(["MessageType": "Paired", "DeviceID": 1])
        try sendMux(["MessageType": "Detached", "DeviceID": 1])
        for _ in 0..<100 where (received.withLock { $0.count } < 3) {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(received.withLock { $0 } == ["Attached", "Paired", "Detached"])
        print("PASS  USBMux Listen handshake filters Result and delivers Attached, Paired and Detached events")

        // 2. Verify refreshIfNeededOnFocus recovers unpaired / locked devices without rescanning healthy or empty states.
        let untrusted = ConnectedIOSDevice(udid: "00008150-0011223344556677", name: "iPhone", productType: "iPhone17,1",
                                           productVersion: "26.0", buildVersion: nil, connection: "USB",
                                           paired: false, airfairSynced: false, airfairStatus: "unknown", statusHint: "unpaired")
        let lockedPaired = ConnectedIOSDevice(udid: "00008150-0011223344556677", name: "iPhone", productType: "iPhone17,1",
                                              productVersion: "26.0", buildVersion: nil, connection: "USB",
                                              paired: true, airfairSynced: false, airfairStatus: "unknown", statusHint: nil)
        let ready = ConnectedIOSDevice(udid: "00008150-0011223344556677", name: "iPhone", productType: "iPhone17,1",
                                       productVersion: "26.0", buildVersion: nil, connection: "USB",
                                       paired: true, airfairSynced: true, airfairStatus: "synced", statusHint: nil)
        var step = 0
        let recovery = DeviceScanner {
            step += 1
            switch step {
            case 1: return .success([])
            case 2: return .success([untrusted])
            case 3: return .success([lockedPaired])
            default: return .success([ready])
            }
        }
        let dummyEvents = PassthroughSubject<Void, Never>().eraseToAnyPublisher()
        recovery.startMonitoring(dummyEvents)
        for _ in 0..<100 where recovery.refreshing { try await Task.sleep(for: .milliseconds(5)) }
        precondition(step == 1 && recovery.devices.isEmpty)
        // Healthy empty state: focus must NOT trigger redundant scan.
        recovery.refreshIfNeededOnFocus()
        precondition(step == 1 && !recovery.refreshing)

        // Plugging in an untrusted phone -> step 2 (paired == false).
        recovery.refresh(afterChange: true)
        for _ in 0..<100 where recovery.refreshing { try await Task.sleep(for: .milliseconds(5)) }
        precondition(step == 2 && recovery.selectedDevice?.paired == false && recovery.hasIncompleteDeviceState)

        // Focus after trusting while locked -> step 3 (paired == true, airfairStatus == "unknown").
        recovery.refreshIfNeededOnFocus()
        for _ in 0..<100 where recovery.refreshing { try await Task.sleep(for: .milliseconds(5)) }
        precondition(step == 3 && recovery.selectedDevice?.paired == true && recovery.hasIncompleteDeviceState)

        // Focus after unlocking -> step 4 (paired == true, airfairStatus == "synced").
        recovery.refreshIfNeededOnFocus()
        for _ in 0..<100 where recovery.refreshing { try await Task.sleep(for: .milliseconds(5)) }
        precondition(step == 4 && recovery.selectedDevice?.airfairStatus == "synced" && !recovery.hasIncompleteDeviceState)

        // Once paired and AFC status is known, returning focus does not rescan.
        recovery.refreshIfNeededOnFocus()
        precondition(step == 4 && !recovery.refreshing)
        print("PASS  Focus recovery refreshes untrusted or locked devices and skips idle or healthy devices")
    }
}
