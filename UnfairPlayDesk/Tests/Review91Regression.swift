import AppKit
import CryptoKit
import SwiftUI
import os

extension InteractionRegression {
    // Real SwiftUI state, fresh per-case preferences, no USB or system trash.
    static func withWorkspace(
        page: Page = .decrypt,
        move: (@Sendable (URL) throws -> Void)? = nil,
        body: (ContentView, URL, URL, UserDefaults) throws -> Void
    ) throws {
        let domain = "test.unfairplay.review91." + UUID().uuidString
        let preferences = UserDefaults(suiteName: domain)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain, isDirectory: true)
            .resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("Library", isDirectory: true)
        try Core.privateDirectory(folder)
        defer {
            preferences.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        preferences.set(folder.path, forKey: "fallbackIPADownloadDirectory")
        let store = Store(root: root, downloadDefaults: preferences)
        precondition(store.canWriteRecords && store.profiles.isEmpty)
        var view = ContentView(store: store, initialPage: page,
            scanner: DeviceScanner(root: root, defaults: preferences, fetch: { .success([]) }))
        var mounted: ContentView?
        view.interactionMount = { mounted = $0 }
        if let move {
            view.testTrashMove = { file in
                precondition(file.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
                try move(file)
            }
        }
        let rect = NSRect(x: 0, y: 0, width: 900, height: 650)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view.defaultAppStorage(preferences))
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        until("fixture mounted") { mounted != nil }
        try body(mounted!, root, folder, preferences)
    }

    static func checkReview91() throws {
        try withWorkspace { v, root, folder, prefs in
            try checkHiddenFiles(v, root: root, folder: folder, prefs: prefs)
        }
        try withWorkspace { v, root, _, _ in try checkReportCollisions(v, root: root) }
        for page in [Page.decrypt, .device, .download] {
            for single in [true, false] {
                try checkReimport(page: page, single: single, partial: false, libraryOnly: false)
                if !single {
                    try checkReimport(page: page, single: false, partial: true, libraryOnly: false)
                    try checkReimport(page: page, single: false, partial: false, libraryOnly: true)
                }
            }
            print("PASS  \(page.rawValue) single and batch moves preserve fresh imports, partial failures and library-only drops")
        }
        try withWorkspace { v, root, _, _ in try checkNoticeOwnership(v, root: root) }
    }

    private static func checkHiddenFiles(_ v: ContentView, root: URL, folder: URL, prefs: UserDefaults) throws {
        let normal = try sample(folder, "Normal")
        let dot = try sample(folder, ".Hidden")
        let flagged = try sample(folder, "FinderHidden")
        let untouched = try sample(folder, ".NotImported")
        precondition(Darwin.chflags(flagged.path, UInt32(UF_HIDDEN)) == 0)
        defer { _ = Darwin.chflags(flagged.path, 0) }
        let hidden: Set<URL> = [dot, flagged]
        v.addInputIPAs([normal, dot, flagged, dot])
        until("picker checked all inputs") { !v.imports.pending && v.inputIPAs == [normal, dot, flagged] }
        func checkScan() {
            let scan = IPAFolderScan(folder: folder, revision: v.ipaFolderRevision,
                                     additionalFiles: v.ipaLibraryFiles, selection: v.inputIPAs)
            var done = false
            Task { @MainActor in
                await scan.run(cache: { [:] }, listed: { listing in
                    precondition((try? listing.get()) == [normal])
                }, apply: { _ in }, observed: { facts in
                    precondition(facts[normal]?.stamp != nil && facts[untouched] == nil)
                    for file in hidden { precondition(facts[file]?.stamp == IPAFileFact.read(file).stamp) }
                }, read: { files, _ in
                    precondition(files.count == 3 && Set(files) == hidden.union([normal]))
                    return [:]
                })
                done = true
            }
            until("hidden files scanned") { done }
            precondition(Set(v.manuallyAddedIPAs) == hidden && v.manuallyAddedIPAs.count == 2)
        }
        checkScan()
        v.selectedIPAs = IPASelection()
        pump()
        checkScan()
        for file in hidden { v.forgetManualIPA(file) }
        precondition(v.acceptDroppedFiles([dot, flagged].map { NSItemProvider(object: $0 as NSURL) }))
        until("drop readable hidden files") { !v.imports.pending && v.inputIPAs == [dot, flagged] }
        checkScan()
        for file in hidden { v.forgetManualIPA(file) }
        v.page = .device
        pump()
        v.selectDeviceIPA(dot)
        until("device hidden picker") { v.deviceSelection?.url == dot }
        precondition(v.acceptDroppedDeviceIPA([NSItemProvider(object: flagged as NSURL)]))
        until("device hidden drop") { v.deviceSelection?.url == flagged }
        v.deviceSelection = nil
        pump()
        checkScan()
        let reopened = Store(root: root, downloadDefaults: prefs)
        precondition(Set(reopened.manualIPAs) == hidden)
        for file in hidden {
            v.forgetManualIPA(file)
            precondition(IPAFileFact.readable(file).stamp != nil)
        }
        precondition(v.manuallyAddedIPAs.isEmpty && !v.ipaLibraryFiles.contains(untouched))
        print("PASS  Hidden files require explicit import, survive deselection and reopening and can be forgotten on both pages")
    }

    private static func checkReportCollisions(_ v: ContentView, root: URL) throws {
        let reports = root.appendingPathComponent("Reports", isDirectory: true)
        try Core.privateDirectory(reports)
        for output in [true, false] {
            let label = output ? "out" : "in"
            let source = try sample(root, "X-" + label)
            let occupied = try sample(root, "Y-" + label)
            let neutral = root.appendingPathComponent("Z-" + label + ".ipa")
            for file in [source, occupied] {
                let hash = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
                let record = [output ? "output" : "input": ["path": file.path, "sha256": hash],
                              output ? "input" : "output": ["path": "other"]]
                try JSONSerialization.data(withJSONObject: record).write(to: reports.appendingPathComponent(file.lastPathComponent + ".json"))
            }
            try FileManager.default.moveItem(at: occupied, to: root.appendingPathComponent("old-" + label + ".ipa"))
            try FileManager.default.moveItem(at: source, to: occupied)
            let pin = IPAFileFact.read(occupied).stamp!
            let expected = source.lastPathComponent + ".json"
            for footer in [true, false] {
                v.selectedIPAs = footer ? selection([occupied]) : IPASelection()
                pump()
                if footer { v.showSelectedIPAReport() } else { v.showIPAReport(occupied, expected: pin) }
                until("independent matching report at reused path") { v.selectedReport != nil || v.noticeText != nil }
                precondition(v.selectedReport?.url.lastPathComponent == expected && v.noticeText == nil)
                v.selectedReport = nil
                pump()
            }
            try FileManager.default.moveItem(at: occupied, to: neutral)
            let moved = try IPASavedReport.find(for: neutral, root: root, expected: IPAFileFact.read(neutral).stamp!)
            precondition(moved.url.lastPathComponent == expected)
            try Data("no report".utf8).write(to: occupied)
            do {
                _ = try IPASavedReport.find(for: occupied, root: root, expected: IPAFileFact.read(occupied).stamp!)
                preconditionFailure("an old occupant must never match")
            } catch { precondition(error.localizedDescription.contains("匹配")) }
        }
        print("PASS  Footer and row report lookup accept independent input or output matches at occupied paths and reject stale reports")
    }

    private static func checkReimport(page: Page, single: Bool, partial: Bool, libraryOnly: Bool) throws {
        let gate = DispatchSemaphore(value: 0)
        let waiting = OSAllocatedUnfairLock(initialState: false)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        try withWorkspace(page: page, move: { url in
            let first = url.lastPathComponent == "A.ipa"
            precondition(first || url.lastPathComponent == "B.ipa")
            calls.withLock { $0.append(url.lastPathComponent) }
            if first {
                try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("moved-A.ipa"))
                try Data("new item".utf8).write(to: url, options: .atomic)
                if !single { return }
            }
            waiting.withLock { $0 = true }
            guard gate.wait(timeout: .now() + 10) == .success else { throw DeskError("move timed out") }
            if !first {
                if partial { throw DeskError("B refused") }
                try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("moved-B.ipa"))
            }
        }) { v, root, _, preferences in
            let a = try sample(root, "A")
            let b = try sample(root, "B")
            let files = single ? [a] : [a, b]
            let pair = selection(files)
            let old = pair.stamps[a]!
            v.store.setManualIPAs(files)
            v.visibleDecryptFiles = Set(files)
            v.selectedIPAs = pair
            v.deviceObservedFiles = Dictionary(uniqueKeysWithValues: files.map { ($0, IPAFileFact.read($0)) })
            let history = files.map { DownloadedIPA(url: $0, appName: "Old", stamp: pair.stamps[$0]) }
            if page == .download {
                precondition(v.store.updateDownloads { $0 = history })
                v.refreshIPAReferences()
                until("verified history") { v.verifiedDownloads.count == files.count }
            } else if page == .device {
                if single { v.deviceSelection = DeviceIPASelection(url: a, stamp: old) }
                else { v.deviceLibrary.batch = pair }
            }
            pump()
            if page == .download {
                v.showDownloads = true
                v.confirmTrashDownloads(only: single ? history[0] : nil)
            } else if single { v.trashSingleIPA(a, displayedStamp: old) }
            else if page == .device { v.requestIPATrash(.device(pair)) }
            else { v.trashSelectedIPAs() }
            until("preview") { v.trashRequest != nil }
            let preview = v.trashRequest!
            precondition(preview.items.map(\.url) == files)
            v.performConfirmedTrash(preview)
            until("move in progress") { waiting.withLock { $0 } && v.runner.busy }
            let fresh = IPAFileFact.readable(a).stamp!
            precondition(!old.matchesIPA(fresh))
            if v.page != .decrypt { v.page = .decrypt; pump() }
            if libraryOnly {
                v.selectedIPAs = IPASelection()
                let ticket = v.imports.begin()
                v.imports.keepInLibraryOnly()
                v.addInputIPAs([a], ticket: ticket)
            } else if partial || single {
                precondition(v.acceptDroppedFiles([NSItemProvider(object: a as NSURL)]))
            } else {
                v.addInputIPAs([a, a])
            }
            until("re-imported replacement") { !v.imports.pending && (libraryOnly || v.selectedIPAs.stamps[a] == fresh) }
            precondition(v.runner.busy && v.manuallyAddedIPAs.contains(a))
            let metadata = IPAMetadata(path: a.path, status: .unknown, name: "New", bundleID: nil,
                version: nil, build: nil, bytes: nil, icon: nil, selectorIDs: nil, selectorScanComplete: nil)
            v.ipaStatuses[a] = IPAStatusEntry(stamp: fresh, metadata: metadata, icon: nil)
            v.deviceObservedFiles[a] = .regular(fresh)
            v.deviceSelection = DeviceIPASelection(url: a, stamp: fresh)
            v.deviceLibrary.batch = selection([a])
            if page == .download {
                precondition(v.store.updateDownloads { rows in
                    rows.removeAll { $0.url == a }
                    rows.append(DownloadedIPA(url: a, appName: "New", stamp: fresh))
                })
            }
            gate.signal()
            until("finished cleanup") { !v.runner.busy && v.movingIPAStamps.isEmpty }
            pump()
            precondition(IPAFileFact.read(a).stamp == fresh)
            precondition(IPAFileFact.read(root.appendingPathComponent("moved-A.ipa")).stamp?.inode == old.inode)
            precondition(v.selectedIPAs.stamps[a] == (libraryOnly ? nil : fresh))
            precondition(v.ipaStatuses[a]?.stamp == fresh && v.deviceObservedFiles[a]?.stamp == fresh)
            precondition(v.deviceSelection?.stamp == fresh && v.deviceLibrary.batch?.stamps[a] == fresh)
            precondition(v.manuallyAddedIPAs.contains(a) && v.ipaLibraryFiles.contains(a))
            precondition(preferences.stringArray(forKey: "importedIPAPaths")?.contains(a.path) == true)
            precondition(calls.withLock { $0 } == files.map(\.lastPathComponent))
            if page == .download { precondition(v.downloadedIPAs.contains { $0.url == a && $0.stamp == fresh }) }
            if partial {
                precondition(v.inputIPAs.contains(b) && v.manuallyAddedIPAs.contains(b))
                precondition(v.diagnosticAlert?.safeDetail.contains("B refused") == true)
                v.alertText = nil
            } else {
                precondition(!v.inputIPAs.contains(b) && !v.manuallyAddedIPAs.contains(b))
            }
            // A second explicit selection after completion must remain idempotent.
            v.addInputIPAs([a])
            until("re-add after callback") { !v.imports.pending && v.selectedIPAs.stamps[a] == fresh }
            precondition(v.manuallyAddedIPAs.filter { $0 == a }.count == 1)
        }
    }

    private static func checkNoticeOwnership(_ v: ContentView, root: URL) throws {
        let d = try sample(root, "Other")
        let e = try sample(root, "Target")
        for changeOther in [true, false] {
            v.selectedIPAs = selection([changeOther ? d : e])
            pump()
            v.trashSingleIPA(e, displayedStamp: IPAFileFact.read(e).stamp)
            until("single pending") { v.trashRequest != nil }
            let request = v.trashRequest!
            try Data(UUID().uuidString.utf8).write(to: changeOther ? d : e, options: .atomic)
            v.refreshIPAReferences()
            if changeOther { until("unrelated warning") { v.inputIPAs.isEmpty && v.noticeText != nil } }
            v.cancelTrash(request)
            until("expired selection removed") { v.inputIPAs.isEmpty }
            pump()
            precondition(v.noticeText == (changeOther ? ContentView.fileChangedMessage : nil))
            v.noticeText = nil
        }
        print("PASS  Cancel preserves another item's identical warning and dismisses only the cancelled preview's late update")
    }
}

