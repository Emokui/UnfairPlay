import AppKit
import CryptoKit
import SwiftUI

// Exercise the actual ContentView state and its lifecycle modifiers with a
// private defaults domain. No real account, USB monitor or file operation panel.
@main @MainActor struct InteractionRegression {
    static func pump(_ duration: TimeInterval = 0.08) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: duration))
    }

    static func until(_ label: String, _ satisfied: () -> Bool) {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !satisfied() && ProcessInfo.processInfo.systemUptime < deadline { pump(0.02) }
        precondition(satisfied(), label)
    }

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try checkReview90()
        try checkReview91()
        try checkReview92()
        let suite = "test.unfairplay.interactions." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try Core.privateDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Library", isDirectory: true)
        try Core.privateDirectory(folder)
        preferences.set(folder.path, forKey: "fallbackIPADownloadDirectory")
        let store = Store(root: root, downloadDefaults: preferences)
        let scanner = DeviceScanner(root: root, defaults: preferences, fetch: { .success([]) })
        var mounted: ContentView?
        var content = ContentView(store: store, initialPage: .decrypt, scanner: scanner)
        content.interactionMount = { mounted = $0 }
        let frame = NSRect(x: 0, y: 0, width: 900, height: 650)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: content.defaultAppStorage(preferences))
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        until("test view did not mount") { mounted != nil }
        let view = mounted!
        try checkReadOnlyWindow(view, root: root, preferences: preferences)
        try checkBatchRefresh(view, folder: folder)
        try checkSelectionMetadata(view, folder: folder)
        let a = root.appendingPathComponent("Earlier.ipa").standardizedFileURL
        let b = root.appendingPathComponent("Latest.ipa").standardizedFileURL
        let reports = root.appendingPathComponent("Reports", isDirectory: true)
        try Core.privateDirectory(reports)
        for file in [a, b] {
            let data = Data(file.lastPathComponent.utf8)
            try data.write(to: file)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let document = ["input": ["path": file.path, "sha256": digest], "output": ["path": "example"]]
            try JSONSerialization.data(withJSONObject: document).write(to: reports.appendingPathComponent(file.lastPathComponent + ".json"))
        }
        let first = IPAFileFact.readable(a).stamp!
        let last = IPAFileFact.readable(b).stamp!

        // Issue both requests before giving the main actor a chance to finish either.
        view.trashSingleIPA(a, displayedStamp: first)
        view.trashSingleIPA(b, displayedStamp: last)
        until("latest trash request") { view.trashRequest != nil }
        let pinned = view.trashRequest!
        precondition(pinned.items.map(\.url) == [b])
        view.trashSingleIPA(a, displayedStamp: first)
        pump()
        precondition(view.trashRequest?.id == pinned.id && view.fileActions.pending == nil)
        view.trashRequest = nil
        // A stale confirmation callback cannot use a later sheet, even for the same path.
        view.trashSingleIPA(b, displayedStamp: last)
        until("second sheet") { view.trashRequest != nil }
        let secondID = view.trashRequest!.id
        precondition(secondID != pinned.id)
        view.performConfirmedTrash(pinned)
        precondition(view.trashRequest?.id == secondID && !view.runner.busy)
        view.trashRequest = nil
        view.trashSingleIPA(a, displayedStamp: first)
        view.page = .account
        pump()
        precondition(view.trashRequest == nil)
        print("PASS  Single trash keeps the latest file, locks the open sheet and drops requests on navigation")

        view.page = .device
        pump()
        let folderKey = view.defaultDownloadFolder.standardizedFileURL
        view.folderListings[folderKey] = .success([a])
        let metadata = IPAMetadata(path: a.path, status: .unknown, name: "Visible only by title", bundleID: nil,
                                   version: nil, build: nil, bytes: nil, icon: nil, selectorIDs: nil, selectorScanComplete: nil)
        let entry = IPAStatusEntry(stamp: first, metadata: metadata, icon: nil)
        view.ipaStatuses[a] = entry
        view.deviceObservedFiles[a] = .regular(first)
        var selection = IPASelection()
        selection.add(a, stamp: first)
        view.deviceLibrary = DeviceIPALibraryState(query: "Visible only", batch: selection)
        precondition(view.visibleDeviceBatch(selection))
        view.ipaStatuses[a] = nil
        view.requestIPATrash(.device(selection))
        precondition(view.fileActions.pending == nil && view.trashRequest == nil)
        view.ipaStatuses[a] = entry
        view.requestIPATrash(.device(selection))
        view.ipaStatuses[a] = nil
        until("batch verification") { view.fileActions.pending == nil }
        precondition(!view.visibleDeviceBatch(selection) && view.trashRequest == nil)
        view.ipaStatuses[a] = entry
        view.requestIPATrash(.device(selection))
        until("visible batch allowed") { view.trashRequest != nil }
        view.ipaStatuses[a] = nil
        view.invalidateHiddenTrash(on: .device)
        precondition(view.trashRequest == nil && view.noticeText != nil)
        view.noticeText = nil
        view.deviceLibrary = DeviceIPALibraryState()
        view.folderListings[folderKey] = .success([])
        print("PASS  Batch trash rechecks visibility during verification and invalidates a hidden open batch")

        let provider = NSItemProvider(object: a as NSURL)
        precondition(view.acceptDroppedDeviceIPA([provider]))
        view.selectDeviceIPA(b)
        until("last manual choice") { view.deviceSelection?.url == b }
        pump()
        precondition(view.deviceSelection?.url == b && !view.manuallyAddedIPAs.contains(a))
        view.deviceSelection = nil
        precondition(view.acceptDroppedDeviceIPA([NSItemProvider(object: a as NSURL)]))
        precondition(view.acceptDroppedDeviceIPA([NSItemProvider(object: b as NSURL)]))
        until("last drop") { view.deviceSelection?.url == b }
        precondition(!view.manuallyAddedIPAs.contains(a))
        precondition(view.acceptDroppedDeviceIPA([NSItemProvider(object: a as NSURL)]))
        view.page = .decrypt
        pump()
        precondition(view.deviceSelection?.url == b && view.fileActions.pending == nil)
        view.openInDevicePermasign(a, expected: last)
        until("replacement rejected") { view.fileActions.pending == nil }
        precondition(view.page == .decrypt && view.noticeText != nil)
        view.noticeText = nil
        print("PASS  Manual selection wins over an outstanding drop, and a changed target cannot navigate")

        // Complete a slow drop after leaving the page, then test explicit cancellation.
        let ticket = view.imports.begin()
        view.page = .account
        pump()
        view.addInputIPAs([a], ticket: ticket)
        until("import completed off page") { view.inputIPAs.contains(a) && !view.imports.pending }
        view.page = .decrypt
        pump()
        precondition(view.manuallyAddedIPAs.contains(a))
        let cancelled = view.imports.begin()
        view.imports = IPAImportQueue()
        view.addInputIPAs([b], ticket: cancelled)
        pump()
        precondition(!view.inputIPAs.contains(b))
        print("PASS  Imports survive navigation and honour explicit cancellation")

        view.deviceSelection = DeviceIPASelection(url: a, stamp: first)
        view.deviceLibrary.batch = selection
        let waiting = view.imports.begin()
        view.forgetManualIPA(a)
        view.addInputIPAs([a], ticket: waiting)
        until("external path forgotten") {
            !view.imports.pending && preferences.stringArray(forKey: "importedIPAPaths") == [b.path]
        }
        precondition(view.deviceSelection == nil && view.deviceLibrary.batch?.files.isEmpty == true)
        precondition(!view.ipaLibraryFiles.contains(a) && !view.inputIPAs.contains(a))
        precondition(IPAFileFact.readable(a).stamp == first)
        print("PASS  Removing a manual entry persists, clears both selections, excludes pending drops and preserves the file")

        view.showIPAReport(a, expected: first)
        view.showIPAReport(b, expected: last)
        until("report for B") { view.selectedReport != nil }
        precondition(view.selectedReport?.document.input.path == b.path)
        view.selectedReport = nil
        view.showIPAReport(root.appendingPathComponent("absent.ipa"), expected: first)
        view.showIPAReport(a, expected: first)
        until("report for A") { view.selectedReport != nil }
        precondition(view.noticeText == nil && view.selectedReport?.document.input.path == a.path)
        view.selectedReport = nil
        view.showIPAReport(b, expected: last)
        view.page = .download
        pump()
        precondition(view.selectedReport == nil && view.noticeText == nil)
        print("PASS  Report success and failure callbacks respect the last request and page")

        let earlier = DownloadedIPA(url: a, appName: "A", stamp: first)
        let latest = DownloadedIPA(url: b, appName: "B", stamp: last)
        precondition(store.updateDownloads { $0 = [earlier, latest] })
        view.showDownloads = true
        pump()
        let imported = root.appendingPathComponent("Pending.ipa").standardizedFileURL
        try Data("Pending".utf8).write(to: imported)
        let delayed = view.imports.begin()
        view.openDownloaded(earlier)
        view.openDownloaded(latest)
        until("latest download action") { view.page == .decrypt }
        precondition(view.inputIPAs == [b])
        view.addInputIPAs([imported], ticket: delayed)
        until("background addition is retained") { !view.imports.pending && view.manuallyAddedIPAs.contains(imported) }
        precondition(view.inputIPAs == [b])
        print("PASS  A late import joins the library without replacing an explicit download selection")
        pump()
        view.page = .download
        pump()
        view.showDownloads = true
        pump()
        let stale = view.fileActions.begin(.download)
        view.showDownloads = false
        pump()
        view.showDownloads = true
        pump()
        precondition(!view.fileActions.finish(stale) && view.page == .download)
        view.showDownloads = false
        view.forgetManualIPA(b)
        precondition(view.ipaLibraryFiles.contains(b) && store.downloadHistory.entries == [earlier, latest])
        print("PASS  Latest download wins, reopening discards old actions and unlinking keeps independent history")

        pump()
        view.showDownloads = true
        pump()
        view.openDownloaded(latest)
        view.openDownloadedInDevice(earlier)
        until("last download handoff") { view.page == .device }
        precondition(view.deviceSelection == DeviceIPASelection(url: a, stamp: first))
        precondition(!view.showDownloads && view.fileActions.pending == nil)
        print("PASS  Download handoff selects the verified device file in a single step")
        pump()
        view.page = .download
        pump()
        let sampleApps = try (100...109).map { id -> CatalogApp in
            let data = try JSONSerialization.data(withJSONObject: ["trackId": id, "trackName": "Example", "bundleId": "demo.\(id)"])
            return try JSONDecoder().decode(CatalogApp.self, from: data)
        }
        for (country, results) in [("JP", Array(sampleApps.reversed())), ("US", Array(sampleApps.dropFirst())), ("GB", sampleApps)] {
            view.catalog.apps = sampleApps
            view.resultFocusID = 100
            view.resultScrollID = 100
            pump()
            view.catalog.selectCountry(country)
            view.catalog.apps = results
            until("region selection reset") { view.resultFocusID == nil && view.resultScrollID == nil }
        }
        view.resultFocusID = 101
        view.catalog.selectCountry("GB")
        pump()
        precondition(view.resultFocusID == 101)
        print("PASS  Storefront changes cancel offscreen keyboard selection without resetting the same store")

        checkSearchKeyboard(store: store, preferences: preferences, scanner: scanner, apps: sampleApps)

        for scheme in [ColorScheme.light, .dark] {
            for (browse, account) in [("日本", "美国"), ("英国", "中国大陆")] {
                for width: CGFloat in [616, 796] {
                    func measure(_ name: String?) -> NSSize {
                        let notice = StoreRegionNotice(browse: browse, account: account, matchingName: name,
                                                       switchAccount: {}, switchStore: {})
                        let host = NSHostingView(rootView: notice.frame(width: width).environment(\.colorScheme, scheme))
                        return host.fittingSize
                    }
                    let long = measure(String(repeating: "长账户名", count: 24))
                    let short = measure("常用")
                    let solo = measure(nil)
                    precondition(long.width == width && long.height > short.height && long.height < 65,
                                 "unexpected region row \(long), compact \(short)")
                    precondition(short.width == width && solo.width == width && solo.height < long.height)
                }
            }
        }
        print("PASS  Narrow footer wraps long account controls separately in light and dark appearances")
    }

    static func sample(_ directory: URL, _ name: String) throws -> URL {
        let file = directory.appendingPathComponent(name + ".ipa").standardizedFileURL
        try Data(("sample " + name).utf8).write(to: file, options: .atomic)
        return file
    }

    static func selection(_ files: [URL]) -> IPASelection {
        var value = IPASelection()
        for file in files { value.add(file, stamp: IPAFileFact.readable(file).stamp!) }
        return value
    }

    private static func checkReadOnlyWindow(_ primary: ContentView, root: URL, preferences: UserDefaults) throws {
        let key = "importedIPAPaths"
        let old = try sample(root, "Initial")
        let added = try sample(root, "PrimaryAdded")
        let temp = try sample(root, "ReaderAdded")
        primary.addInputIPAs([old])
        until("initial path") { preferences.stringArray(forKey: key) == [old.path] }
        let reader = Store(root: root, downloadDefaults: preferences)
        precondition(primary.store.canWriteRecords && !reader.storageReady && !reader.canWriteRecords)
        let scanner = DeviceScanner(root: root, defaults: preferences, fetch: { .success([]) })
        var mounted: ContentView?
        var content = ContentView(store: reader, initialPage: .decrypt, scanner: scanner)
        content.interactionMount = { mounted = $0 }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: content.defaultAppStorage(preferences))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        until("second window") { mounted != nil }
        let secondary = mounted!
        reader.error = nil
        precondition(secondary.manuallyAddedIPAs == [old])
        primary.forgetManualIPA(old)
        primary.addInputIPAs([added])
        until("replace manual record") { preferences.stringArray(forKey: key) == [added.path] }
        secondary.addInputIPAs([temp])
        until("read-only local selection") { secondary.inputIPAs == [temp] }
        pump()
        precondition(secondary.manuallyAddedIPAs == [old, temp] && preferences.stringArray(forKey: key) == [added.path])
        precondition(secondary.currentProcessingContext(verifyOnly: false) == nil)
        precondition(secondary.currentExportContext(inputs: [temp], stamps: secondary.selectedIPAs.stamps) == nil)
        secondary.trashSelectedIPAs()
        secondary.trashSingleIPA(temp, displayedStamp: IPAFileFact.readable(temp).stamp)
        pump()
        precondition(secondary.trashRequest == nil && secondary.fileActions.pending == nil)
        secondary.page = .device
        pump()
        let other = try sample(root, "ReaderPicked")
        secondary.selectDeviceIPA(other)
        until("device local selection") { secondary.manuallyAddedIPAs.contains(other) }
        pump()
        let stamp = IPAFileFact.read(other).stamp!
        let item = IPAMetadata(path: other.path, status: .encrypted, name: "Local", bundleID: nil, version: nil,
                               build: nil, bytes: nil, icon: nil, selectorIDs: [IPAMetadata.a775SelectorID], selectorScanComplete: true)
        secondary.activeAirFairProvider = .threeU
        secondary.ipaStatuses[other] = IPAStatusEntry(stamp: stamp, metadata: item, icon: nil)
        precondition(secondary.visibleDeviceRows([other]).rows.first?.state.canAttempt == true)
        precondition(secondary.currentExportContext(inputs: [other], stamps: [other: stamp]) == nil)
        secondary.trashSingleIPA(other, displayedStamp: stamp)
        secondary.deviceLibrary.batch = selection([other])
        secondary.requestIPATrash(.device(secondary.deviceLibrary.batch!))
        secondary.page = .download
        secondary.confirmTrashDownloads()
        precondition(secondary.trashRequest == nil && secondary.fileActions.pending == nil)
        secondary.activeAirFairProvider = .i4
        precondition(preferences.stringArray(forKey: key) == [added.path])
        primary.forgetManualIPA(added)
        until("reset manual list") { preferences.stringArray(forKey: key) == [] }
        print("PASS  Real store lock keeps read-only additions local on both pages and blocks trash requests")
    }

    private static func checkBatchRefresh(_ view: ContentView, folder: URL) throws {
        for page in [Page.decrypt, .device] {
            view.page = page
            pump()
            let a = try sample(folder, "Keep")
            let b = try sample(folder, "Replace")
            let pair = selection([a, b])
            func select(_ items: IPASelection) {
                if page == .device {
                    view.folderListings[folder.standardizedFileURL] = .success([a, b])
                    view.deviceObservedFiles = [a: IPAFileFact.read(a), b: IPAFileFact.read(b)]
                    view.deviceLibrary = DeviceIPALibraryState(batch: items)
                } else { view.selectedIPAs = items }
            }
            let source: TrashSelection = page == .device ? .device(pair) : .decrypt(pair)
            select(pair)
            pump()
            let pending = view.fileActions.begin(.batchTrash(source))
            select(selection([a]))
            until("obsolete check cancelled") { view.fileActions.pending == nil }
            precondition(!view.fileActions.finish(pending) && view.trashRequest == nil)
            view.noticeText = nil
            select(pair)
            pump()
            view.requestIPATrash(source)
            until("batch sheet before cancellation") { view.trashRequest != nil }
            let first = view.trashRequest!
            view.reportTrashChange(first)
            view.cancelTrash(first)
            pump()
            precondition(view.noticeText == nil && view.trashRequest == nil)
            view.requestIPATrash(source)
            until("reopened batch") { view.trashRequest != nil }
            let active = view.trashRequest!
            view.cancelTrash(first)
            precondition(view.trashRequest?.id == active.id && active.items.count == 2)
            try Data("replacement at same path".utf8).write(to: b, options: .atomic)
            if page == .device {
                view.deviceObservedFiles[b] = IPAFileFact.read(b)
                view.deviceLibrary.restrictBatch(to: selection([a, b]))
                precondition(view.visibleDeviceBatch(view.deviceLibrary.batch!))
            } else {
                view.refreshIPAReferences()
            }
            until("close changed batch immediately") { view.trashRequest == nil && view.noticeText != nil }
            precondition(view.noticeText == ContentView.fileChangedMessage)
            let current = page == .device ? view.deviceLibrary.batch : view.selectedIPAs
            precondition(current?.files == [a] && !view.hasHiddenSelection)
            view.performConfirmedTrash(active)
            pump()
            precondition(IPAFileFact.read(a).stamp == pair.stamps[a] && !view.runner.busy)
            view.noticeText = nil
            let fresh = selection([a, b])
            let batch = DeviceIPALibraryState(query: "Keep", batch: fresh)
            let facts = [a: IPAFileFact.read(a), b: IPAFileFact.read(b)]
            let filtered = DeviceIPAResults(files: [a, b], statuses: [:], observed: facts, finished: true,
                                            library: batch, classify: { _ in .unknown })
            precondition(filtered.hidesSelection(fresh) && !filtered.hidesSelection(pair))
            let moved = DeviceIPAResults(files: [a], statuses: [:], observed: facts, finished: true,
                                         library: batch, classify: { _ in .unknown })
            precondition(!moved.hidesSelection(fresh))
            select(fresh)
            pump()
            view.requestIPATrash(page == .device ? .device(fresh) : .decrypt(fresh))
            until("foreground confirmation") { view.trashRequest != nil }
            try FileManager.default.moveItem(at: b, to: folder.appendingPathComponent("Removed-\(page)"))
            // No notification or manual rescan. Simulate another process editing the folder.
            until("foreground move invalidates snapshot") { view.trashRequest == nil }
            precondition(view.noticeText == ContentView.fileChangedMessage)
            precondition((page == .device ? view.deviceLibrary.batch : view.selectedIPAs)?.files == [a])
            precondition(IPAFileFact.read(a).stamp == pair.stamps[a])
            view.noticeText = nil
            view.deviceLibrary = DeviceIPALibraryState()
            view.selectedIPAs = IPASelection()
            view.folderListings[folder.standardizedFileURL] = .success([])
            pump()
            print("PASS  \(page) invalidates pending and visible batches on disk changes, cancel clears only the stale notice")
        }
        view.page = .decrypt
        pump()
    }

    private static func checkSelectionMetadata(_ view: ContentView, folder: URL) throws {
        let a = try sample(folder, "Reused")
        let b = try sample(folder, "Other")
        let old = IPAFileFact.read(a).stamp!
        try Data("same name, different file".utf8).write(to: a, options: .atomic)
        let pair = selection([a, b])
        let new = pair.stamps[a]!
        func entry(_ stamp: Core.FileStamp, _ status: IPAEncryptionStatus, matched: Bool = false) -> IPAStatusEntry {
            let metadata = IPAMetadata(path: a.path, status: status, name: "Sample", bundleID: nil, version: nil,
                                       build: nil, bytes: nil, icon: nil, selectorIDs: matched ? [IPAMetadata.a775SelectorID] : nil,
                                       selectorScanComplete: matched)
            return IPAStatusEntry(stamp: stamp, metadata: metadata, icon: nil)
        }
        view.selectedIPAs = pair
        view.activeAirFairProvider = .i4
        view.ipaStatuses[a] = entry(old, .clear)
        precondition(!old.matchesIPA(new) && view.selectedMetadata(a) == nil)
        precondition(view.decryptableIPAs == [a, b] && view.c1f2EligibleSelectedIPAs == [a, b])
        precondition(view.resolveC1F2Model(for: a) != .clearNotSupported)
        view.ipaStatuses[a] = entry(old, .encrypted, matched: true)
        precondition(view.resolveC1F2Model(for: a) != .alreadyTarget(.i4))
        precondition(view.c1f2EligibleSelectedIPAs == [a, b])
        view.ipaStatuses[a] = entry(new, .clear)
        precondition(view.decryptableIPAs == [b] && view.c1f2EligibleSelectedIPAs == [b])
        print("PASS  A replaced file cannot inherit cached status, metadata or an already-matched decision")
        view.ipaStatuses[a] = entry(new, .encrypted, matched: true)
        view.selectedIPAs = selection([a])
        precondition(view.c1f2EligibleSelectedIPAs.isEmpty)
        precondition(view.currentExportContext(inputs: [a], stamps: view.selectedIPAs.stamps) == nil)
        view.selectedIPAs = pair
        precondition(view.c1f2EligibleSelectedIPAs == [b] && view.decryptableIPAs == [a, b])
        let original = view.currentExportContext(inputs: [b], stamps: pair.stamps)
        precondition(original != nil)
        view.activeAirFairProvider = .threeU
        precondition(view.c1f2EligibleSelectedIPAs == pair.files)
        precondition(view.currentExportContext(inputs: [b], stamps: pair.stamps) != original)
        view.activeAirFairProvider = .i4
        view.selectedIPAs.remove([a])
        precondition(view.currentExportContext(inputs: [b], stamps: pair.stamps) == nil)
        view.selectedIPAs = pair
        precondition(view.currentExportContext(inputs: [b], stamps: pair.stamps) == original)
        view.hasHiddenSelection = true
        precondition(view.currentExportContext(inputs: [b], stamps: pair.stamps) == nil)
        view.hasHiddenSelection = false
        view.page = .account
        precondition(view.currentExportContext(inputs: [b], stamps: pair.stamps) == nil)
        view.selectedIPAs = IPASelection()
        view.ipaStatuses = [:]
        view.page = .decrypt
        pump()
        print("PASS  Already-matched rows are skipped and a changed channel, selection, visibility or page invalidates a save panel")
    }

    // NSWindow event delivery requires a graphical session. Use the same view and
    // handlers as the app, but send events only to this transparent test window.
    private static func checkSearchKeyboard(store: Store, preferences: UserDefaults, scanner: DeviceScanner, apps: [CatalogApp]) {
        var mounted: ContentView?
        var content = ContentView(store: store, initialPage: .download, scanner: scanner)
        content.interactionSearch = true
        content.interactionMount = { mounted = $0 }
        let frame = NSRect(x: 0, y: 0, width: 680, height: 550)
        let window = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        window.alphaValue = 0
        let host = NSHostingView(rootView: content.defaultAppStorage(preferences))
        window.contentView = host
        host.frame = frame
        window.orderBack(nil)
        window.makeKey()
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        until("keyboard view mounted") { mounted != nil }
        let view = mounted!
        func send(_ key: String, code: UInt16) {
            let flags: NSEvent.ModifierFlags = code == 36 ? [] : [.function, .numericPad]
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
            window.sendEvent(event)
            pump()
        }
        view.catalog.fixtureSearch = { country in
            try await Task.sleep(for: .milliseconds(140))
            switch country {
            case "JP": return apps.reversed()
            case "CA": return Array(apps.dropFirst())
            default: return apps
            }
        }
        view.query.edit("Example")
        view.searchApps()
        until("initial results focused") { view.catalog.searched && view.searchFocus == .results }
        send("\u{f701}", code: 125)
        precondition(view.resultFocusID == apps.first?.id)
        for country in ["JP", "US", "GB", "CA", "US"] {
            view.catalog.selectCountry(country)
            until("focus after switching to \(country)") { view.catalog.searched && view.searchFocus == .results }
            pump()
            send("\r", code: 36)
            precondition(!view.showAppDetails && view.resultFocusID == nil)
            send("\u{f701}", code: 125)
            precondition(view.resultFocusID == view.catalog.apps.first?.id)
        }
        send("\u{f701}", code: 125)
        precondition(view.resultFocusID == apps[1].id)
        send("\u{f700}", code: 126)
        precondition(view.resultFocusID == apps[0].id)
        send("\r", code: 36)
        until("opens the selected app") { view.showAppDetails && view.appLink == String(apps[0].id) }
        print("PASS  AppKit arrow keys and Return target only visible results after repeated storefront switches")
    }
}
