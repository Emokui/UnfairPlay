import AppKit
import CryptoKit
import SwiftUI
import os

// These scenarios exercise real SwiftUI state and store locks. Any successful
// test move is confined to the freshly created fixture directory.
extension InteractionRegression {
    static func checkReview90() throws {
        let suite = "test.unfairplay.handoff." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try Core.privateDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Library", isDirectory: true)
        let moved = root.appendingPathComponent("TestMoves", isDirectory: true)
        try Core.privateDirectory(folder)
        try Core.privateDirectory(moved)
        prefs.set(folder.path, forKey: "fallbackIPADownloadDirectory")
        let key = "importedIPAPaths"
        let initial = try sample(root, "Initial")
        let added = try sample(root, "Added")
        let later = try sample(root, "Later")
        var previous: Store? = Store(root: root, downloadDefaults: prefs)
        previous!.setManualIPAs([initial])
        let moves = OSAllocatedUnfairLock(initialState: [URL]())
        var mounted: ContentView?
        var pending = ContentView(store: Store(root: root, downloadDefaults: prefs), initialPage: .decrypt,
                                  scanner: DeviceScanner(root: root, defaults: prefs, fetch: { .success([]) }))
        pending.interactionMount = { mounted = $0 }
        pending.testTrashMove = { file in
            moves.withLock { $0.append(file) }
            guard file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL else {
                preconditionFailure("unexpected move outside the test library")
            }
            try FileManager.default.moveItem(at: file, to: moved.appendingPathComponent(UUID().uuidString))
        }
        previous!.setManualIPAs([added])
        previous = nil
        pump()
        let rect = NSRect(x: 0, y: 0, width: 900, height: 650)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: pending.defaultAppStorage(prefs))
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        until("mount after lock handoff") { mounted != nil }
        let v = mounted!
        let owner = v.store
        precondition(owner.canWriteRecords && v.manuallyAddedIPAs == [added])
        v.addInputIPAs([later])
        until("new owner wrote the current list") { prefs.stringArray(forKey: key) == [added.path, later.path] }
        prefs.set([later.path, initial.path], forKey: key)
        owner.setManualIPAs([added])
        precondition(owner.manualIPAs == [initial] && prefs.stringArray(forKey: key) == [initial.path])
        v.selectedIPAs = IPASelection()
        owner.setManualIPAs([])
        print("PASS  Deferred lock handoff, latest baseline and delta merge preserve later additions and removals")

        let reader = Store(root: root, downloadDefaults: prefs)
        precondition(!reader.canWriteRecords && reader.jobWriter == nil)
        let jobs = root.appendingPathComponent("Jobs")
        for account in [nil, UUID()] {
            do {
                _ = try WorkStage.create(beside: initial, writer: reader.jobWriter, accountID: account)
                preconditionFailure("a read-only instance registered a job")
            } catch { precondition(error.localizedDescription.contains("只读")) }
        }
        precondition(!FileManager.default.fileExists(atPath: jobs.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(!names.contains { $0.hasPrefix(".unfairplay-work-") })
        let stage = try WorkStage.create(beside: initial, writer: owner.jobWriter)
        precondition(FileManager.default.fileExists(atPath: stage.registry.path))
        try stage.cleanup()
        print("PASS  Shared job registration requires the writer lock before creating a stage or registry")

        try checkExplicitImports(v, root: root, folder: folder, prefs: prefs)
        try checkReportPins(v, root: root, folder: folder)
        try checkArchiveDiagnostics(v, root: root, folder: folder)
        try checkTrashMatrix(v, folder: folder, moves: moves)
        try checkPanelContexts(v, folder: folder)
    }

    private static func status(_ file: URL, _ stamp: Core.FileStamp, _ state: IPAEncryptionStatus,
                               name: String = "Earlier", matched: Bool = false) -> IPAStatusEntry {
        let metadata = IPAMetadata(path: file.path, status: state, name: name, bundleID: nil,
            version: nil, build: nil, bytes: nil, icon: nil,
            selectorIDs: matched ? [IPAMetadata.a775SelectorID] : nil, selectorScanComplete: matched)
        return IPAStatusEntry(stamp: stamp, metadata: metadata, icon: nil)
    }

    private static func checkExplicitImports(_ v: ContentView, root: URL, folder: URL, prefs: UserDefaults) throws {
        let outside = try sample(root, "Replaced")
        v.addInputIPAs([outside])
        until("first import") { v.inputIPAs == [outside] }
        let old = v.selectedIPAs.stamps[outside]!
        v.ipaStatuses[outside] = status(outside, old, .clear)
        _ = try sample(root, "Replaced")
        let newest = IPAFileFact.read(outside).stamp!
        precondition(!old.matchesIPA(newest))
        v.addInputIPAs([outside, outside])
        until("explicit replacement") { !v.imports.pending && v.selectedIPAs.stamps[outside] == newest }
        precondition(v.inputIPAs == [outside] && v.manuallyAddedIPAs == [outside] && v.selectedMetadata(outside) == nil)
        _ = try sample(root, "Replaced")
        v.refreshIPAReferences()
        until("background replacement discarded") { v.inputIPAs.isEmpty }
        v.noticeText = nil
        precondition(v.acceptDroppedFiles([NSItemProvider(object: outside as NSURL)]))
        until("second drag") { v.inputIPAs == [outside] && !v.imports.pending }
        precondition(v.selectedIPAs.stamps[outside] == IPAFileFact.read(outside).stamp)
        v.forgetManualIPA(outside)
        print("PASS  Explicit re-add and repeated drops refresh the pin, background replacement cannot inherit it")

        var saved = [URL]()
        for page in [Page.decrypt, .device] {
            v.page = page
            pump()
            let file = try sample(root, "StaleHistory-" + page.rawValue)
            let stamp = IPAFileFact.read(file).stamp!
            let id = UUID()
            let history = DownloadedIPA(url: file, appName: "Historic", accountID: id, stamp: stamp)
            precondition(v.store.updateDownloads { $0.append(history) })
            v.refreshIPAReferences()
            until("valid history appears") { v.ipaLibraryFiles.contains(file) }
            v.rememberImports([(file, stamp)])
            precondition(!v.manuallyAddedIPAs.contains(file))
            _ = try sample(root, "StaleHistory-" + page.rawValue)
            v.refreshIPAReferences()
            until("stale history does not list replacement") { !v.ipaLibraryFiles.contains(file) }
            if page == .device {
                precondition(v.acceptDroppedDeviceIPA([NSItemProvider(object: file as NSURL)]))
                until("explicit device drop") { v.deviceSelection?.url == file }
                v.deviceSelection = nil
                v.selectDeviceIPA(file)
                until("explicit device picker") { v.deviceSelection?.url == file }
                v.deviceSelection = nil
            } else {
                v.addInputIPAs([file, file])
                until("external replacement added") { v.inputIPAs == [file] }
                v.selectedIPAs.remove([file])
            }
            saved.append(file)
            pump()
            precondition(v.ipaLibraryFiles.contains(file) && v.manuallyAddedIPAs == saved)
            precondition(v.downloadedIPAs.contains { $0.identity == history.identity })
            let latest = IPAFileFact.read(file)
            let entry = status(file, stamp, .encrypted)
            let profiles = [Profile(id: id, name: "Previous")]
            let old = DeviceIPAResults(files: [file], statuses: [file: entry], observed: [file: .regular(stamp)],
                                       finished: true, library: DeviceIPALibraryState(), classify: { _ in .unknown })
            let current = DeviceIPAResults(files: [file], statuses: [file: entry], observed: [file: latest],
                                           finished: true, library: DeviceIPALibraryState(), classify: { _ in .unknown })
            precondition(old.rows[0].entry?.downloadOrigin(for: file, downloads: [history], profiles: profiles) == "下载档案 · Previous")
            precondition(current.rows[0].entry?.downloadOrigin(for: file, downloads: [history], profiles: profiles) == nil)
            let fresh = status(file, latest.stamp!, .encrypted)
            precondition(fresh.downloadOrigin(for: file, downloads: [history], profiles: profiles) == nil)
        }
        let reopened = Store(root: root, downloadDefaults: prefs)
        precondition(reopened.manualIPAs == saved && reopened.downloadHistory.entries.count == 2)
        let local = try sample(folder, "AlreadyInFolder")
        v.rememberImports([(local, IPAFileFact.read(local).stamp!)])
        precondition(v.manuallyAddedIPAs == saved)
        precondition(v.store.updateDownloads { $0 = [] })
        v.store.setManualIPAs([])
        v.page = .decrypt
        pump()
        print("PASS  Both pages retain outside replacements across deselection and reopening without borrowing old download labels")
    }

    private static func checkReportPins(_ v: ContentView, root: URL, folder: URL) throws {
        let reports = root.appendingPathComponent("Reports", isDirectory: true)
        try Core.privateDirectory(reports)
        for footer in [true, false] {
            let name = footer ? "Footer" : "Menu"
            let file = try sample(folder, name)
            let old = IPAFileFact.read(file).stamp!
            v.selectedIPAs = footer ? selection([file]) : IPASelection()
            pump()
            let bytes = Data(("new " + name).utf8)
            try bytes.write(to: file, options: .atomic)
            let new = IPAFileFact.read(file).stamp!
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let document = ["input": ["path": file.path, "sha256": hash], "output": ["path": "NEW_" + name]]
            try JSONSerialization.data(withJSONObject: document).write(to: reports.appendingPathComponent(name + ".json"))
            if footer { v.showSelectedIPAReport() } else { v.showIPAReport(file, expected: old) }
            until("old pin cannot show the replacement report") { v.noticeText != nil }
            precondition(v.selectedReport == nil && v.noticeText == ContentView.fileChangedMessage)
            until("discard failed selection") { v.inputIPAs.isEmpty }
            v.noticeText = nil
            if footer {
                v.selectedIPAs = selection([file])
                pump()
                v.showSelectedIPAReport()
            } else { v.showIPAReport(file, expected: new) }
            until("fresh pin opens valid report") { v.selectedReport != nil }
            precondition(v.selectedReport?.document.output.path == "NEW_" + name)
            v.selectedReport = nil
            v.selectedIPAs = IPASelection()
            pump()
            v.showIPAReport(file, expected: new)
            try bytes.write(to: file, options: .atomic)
            until("even identical bytes do not replace a pinned identity") { v.noticeText != nil }
            precondition(v.selectedReport == nil)
            v.noticeText = nil
            let clone = folder.appendingPathComponent(name + "-copy.ipa")
            try bytes.write(to: clone)
            let report = try IPASavedReport.find(for: clone, root: root, expected: IPAFileFact.read(clone).stamp!)
            precondition(report.document.output.path == "NEW_" + name)
        }
        print("PASS  Footer and row reports reject path reuse before or during lookup, new selection and digest-only lookup still work")
    }

    private static func checkArchiveDiagnostics(_ v: ContentView, root: URL, folder: URL) throws {
        for name in ["内部项目Alpha Cookie=Demo", "内部项目Alpha Authorization=Demo",
                     #"内部项目Alpha ["preview.ipa"]"#, #"内部项目Alpha {"error":"test.ipa"}"#,
                     "内部项目Alpha“试用”Beta", "内部项目Alpha，Beta", "内部项目Alpha (2)", "内部项目Alpha\n\n处理 预览",
                     "内部项目Alpha Demo@x", #"内部项目Alpha \u0061@x"#, #"内部项目Alpha \u0061-Beta"#,
                     #"内部项目Alpha \u0061 token=demo"#, #"内部项目Alpha \u0020 Demo@x"#] {
            let file = try sample(folder, name)
            let stamp = IPAFileFact.read(file).stamp!
            let id = UUID()
            let publication = Core.Publication(url: file, stamp: stamp, parent: Core.DirectoryStamp(folder))
            _ = try Core.savePendingArchivedReport(accountID: id, inputName: "sample.ipa", publication: publication,
                outputStamp: stamp, root: root, finalizedReportData: Data("{}".utf8))
            _ = try sample(folder, name)
            v.retryPendingAccountReports(id)
            until("retry archive alert") { v.diagnosticAlert != nil }
            let d = v.diagnosticAlert!
            precondition(d.detail.contains(name))
            for text in [d.safeDetail, d.report] {
                precondition(!text.contains("内部项目Alpha") && !text.contains("试用") && !text.contains("预览"))
                precondition(text.contains("归档解密报告仍未完成") && text.contains("已被移走或变化"))
            }
            v.alertText = nil
            pump()
        }
        print("PASS  Actual archive retry callback protects the exact name and retains the raw local error")
    }

    private static func checkTrashMatrix(_ v: ContentView, folder: URL, moves: OSAllocatedUnfairLock<[URL]>) throws {
        for page in [Page.decrypt, .device, .download] {
            for single in [true, false] {
                v.page = page
                pump()
                let label = page.rawValue + (single ? "-single" : "-batch")
                for scenario in ["replace", "move", "immediate", "source", "success"] {
                    let a = try sample(folder, "A-" + label + scenario)
                    let b = try sample(folder, "B-" + label + scenario)
                    let pair = selection([a, b])
                    let stamp = pair.stamps[b]!
                    let history = pair.files.map { DownloadedIPA(url: $0, appName: "Example", stamp: pair.stamps[$0]) }
                    v.visibleDecryptFiles = [a, b]
                    v.folderListings[folder.standardizedFileURL] = .success([a, b])
                    v.deviceObservedFiles = [a: IPAFileFact.read(a), b: IPAFileFact.read(b)]
                    if page == .download {
                        precondition(v.store.updateDownloads { $0 = history })
                        v.refreshIPAReferences()
                        until("verified " + label) { v.verifiedDownloads.count == 2 }
                    } else if page == .device {
                        if !single { v.deviceLibrary = DeviceIPALibraryState(batch: pair) }
                        else if scenario != "move" { v.deviceSelection = DeviceIPASelection(url: b, stamp: stamp) }
                    } else { v.selectedIPAs = single ? selection([scenario == "move" ? a : b]) : pair }
                    pump()
                    func request() -> TrashRequest {
                        if page == .download {
                            v.showDownloads = true
                            v.confirmTrashDownloads(only: single ? history[1] : nil)
                        } else if single { v.trashSingleIPA(b, displayedStamp: stamp) }
                        else if page == .device { v.requestIPATrash(.device(pair)) }
                        else { v.trashSelectedIPAs() }
                        until("preview " + label + scenario) { v.trashRequest != nil }
                        let preview = v.trashRequest!
                        precondition(preview.items.map(\.url) == (single ? [b] : [a, b]))
                        return preview
                    }
                    let before = moves.withLock { $0.count }
                    let first = request()
                    if scenario == "source" { v.noticeText = "unrelated" } else { v.reportTrashChange(first) }
                    v.cancelTrash(first)
                    precondition(v.noticeText == (scenario == "source" ? "unrelated" : nil))
                    v.noticeText = nil
                    let current = request()
                    v.performConfirmedTrash(first)
                    v.cancelTrash(first)
                    precondition(v.trashRequest?.id == current.id)
                    switch scenario {
                    case "source":
                        if page == .download { precondition(v.store.updateDownloads { $0.removeLast() }) }
                        else if page == .decrypt { v.visibleDecryptFiles = [a]; v.hasHiddenSelection = !single }
                        else { v.deviceLibrary.query = "absent" }
                        v.performConfirmedTrash(current)
                    case "move":
                        try FileManager.default.moveItem(at: b, to: folder.appendingPathComponent(UUID().uuidString))
                    case "success":
                        v.performConfirmedTrash(current)
                        v.performConfirmedTrash(current)
                    default:
                        try Data("replacement".utf8).write(to: b, options: .atomic)
                        if scenario == "immediate" { v.performConfirmedTrash(current) }
                        else { v.refreshIPAReferences() }
                    }
                    until("dismiss " + label + scenario) { v.trashRequest == nil && !v.runner.busy }
                    pump()
                    if scenario == "success" {
                        let targets = moves.withLock { Array($0.dropFirst(before)) }
                        precondition(targets == (single ? [b] : [a,b]))
                        precondition(IPAFileFact.read(b) == .missing && v.noticeText == nil)
                    } else {
                        precondition(moves.withLock { $0.count } == before, "partial move " + label + scenario)
                        precondition(IPAFileFact.read(a).stamp == pair.stamps[a] && v.noticeText != nil)
                        if scenario != "source" && page != .download && !single {
                            precondition((page == .device ? v.deviceLibrary.batch : v.selectedIPAs)?.files == [a])
                        }
                        if scenario == "move" && single && page == .decrypt { precondition(v.inputIPAs == [a]) }
                    }
                    v.deviceLibrary = DeviceIPALibraryState()
                    v.selectedIPAs = IPASelection()
                    v.hasHiddenSelection = false
                    v.deviceSelection = nil
                    v.visibleDecryptFiles = nil
                    v.noticeText = nil
                    v.alertText = nil
                    if page == .download { precondition(v.store.updateDownloads { $0 = [] }) }
                    pump()
                }
                print("PASS  \(label) validates cancel/reopen, move, replace, immediate confirm, visibility, history and exactly-once success")
            }
        }
    }

    private static func checkPanelContexts(_ v: ContentView, folder: URL) throws {
        let a = try sample(folder, "PanelA")
        let b = try sample(folder, "PanelB")
        let pair = selection([a,b])
        let account = UUID()
        v.store.profiles = [Profile(id: account, name: "First")]
        v.store.selected = account
        v.store.modelReady = true
        v.page = .decrypt
        v.selectedIPAs = pair
        v.ipaStatuses = [:]
        let original = v.currentProcessingContext(verifyOnly: false)
        let verification = v.currentProcessingContext(verifyOnly: true)
        precondition(original?.inputs == [a,b] && verification?.inputs == [a,b])
        v.ipaStatuses[a] = status(a, pair.stamps[a]!, .clear)
        precondition(v.currentProcessingContext(verifyOnly: false)?.inputs == [b])
        precondition(v.currentProcessingContext(verifyOnly: true) == verification)
        v.ipaStatuses[b] = status(b, pair.stamps[b]!, .clear)
        precondition(v.currentProcessingContext(verifyOnly: false) == nil)
        v.ipaStatuses = [:]
        precondition(v.currentProcessingContext(verifyOnly: false) == original)
        v.hasHiddenSelection = true
        precondition(v.currentProcessingContext(verifyOnly: true) == nil)
        v.hasHiddenSelection = false
        let pending = v.imports.begin()
        precondition(v.currentProcessingContext(verifyOnly: false) == nil)
        _ = v.imports.finish(pending, IPAImportQueue.Batch(requested: 0, items: []))
        v.store.selected = nil
        precondition(v.currentProcessingContext(verifyOnly: false) == nil)
        v.store.profiles = []
        print("PASS  Processing panel rejects changed subset, empty set, hidden rows, pending imports and changed account")
        v.page = .device
        v.selectedIPAs = IPASelection()
        pump()
        v.activeAirFairProvider = .threeU
        v.deviceSelection = nil
        v.folderListings[folder.standardizedFileURL] = .success([a,b])
        let stamp = pair.stamps[a]!
        v.deviceObservedFiles = [a: .regular(stamp)]
        v.ipaStatuses[a] = status(a, stamp, .encrypted, matched: true)
        v.deviceLibrary = DeviceIPALibraryState(query: "Earlier")
        func context() -> ContentView.ExportContext? { v.currentExportContext(inputs: [a], stamps: [a: stamp]) }
        let row = context()
        precondition(row != nil)
        v.ipaStatuses[a] = status(a, stamp, .encrypted, name: "Later", matched: true)
        precondition(context() == nil)
        v.deviceLibrary.query = ""
        precondition(context() == row)
        v.deviceLibrary.filter = .matched
        precondition(context() == nil)
        v.deviceLibrary.filter = .all
        v.deviceSelection = DeviceIPASelection(url: b, stamp: pair.stamps[b]!)
        precondition(context() != nil && context() != row)
        v.deviceSelection = DeviceIPASelection(url: a, stamp: stamp)
        precondition(context() != nil)
        v.deviceObservedFiles[a] = .missing
        precondition(context() == nil)
        v.deviceObservedFiles[a] = .regular(stamp)
        v.ipaStatuses[a] = status(a, stamp, .unknown)
        precondition(context() == nil)
        v.ipaStatuses[a] = status(a, stamp, .encrypted, matched: true)
        v.activeAirFairProvider = .i4
        precondition(context() == nil)
        v.activeAirFairProvider = .threeU
        v.deviceLibrary.batch = pair
        precondition(context() == nil)
        v.deviceLibrary = DeviceIPALibraryState()
        v.deviceSelection = nil
        v.folderListings[folder.standardizedFileURL] = .success([])
        precondition(context() == nil)
        print("PASS  Context menu and selected device export both check visibility, source row, status, target and selection")
    }
}

