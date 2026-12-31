import Foundation
import SwiftUI
import AppKit

// Opt-in graphical test. Only the test application's own windows receive Esc.
// DESK_TESTING fails closed if any confirmation reaches a real file operation.
@MainActor @main struct NativeTrashRegression {
    static func pump(_ delay:TimeInterval=0.14) { RunLoop.current.run(until: Date(timeIntervalSinceNow:delay)) }
    static func wait(_ label:String, until condition:()->Bool) {
        let limit = Date(timeIntervalSinceNow: 5)
        while !condition() && Date() < limit {pump(0.03)}
        if !condition() {print("NO",label); exit(2)}
    }
    static func mount(_ store: Store, _ prefs: UserDefaults) -> (NSWindow, ContentView) {
        let scanner = DeviceScanner(root: store.root, defaults: prefs, fetch: { .success([]) })
        var view: ContentView?
        var v = ContentView(store:store, initialPage:mode.hasPrefix("device") ? .device : (mode.hasPrefix("history") ? .download : .decrypt), scanner:scanner)
        v.interactionMount = { view = $0 }
        let rect = NSRect(x:0,y:0,width:900,height:650)
        let w = NSWindow(contentRect:rect,styleMask:.titled,backing:.buffered,defer:false)
        let host = NSHostingView(rootView:v.defaultAppStorage(prefs))
        w.contentView=host; host.frame=rect; host.layoutSubtreeIfNeeded()
        w.alphaValue=0; w.orderBack(nil); w.makeKey()
        wait("mount") { view != nil }
        return (w, view!)
    }
    static var mode = ""
    static func main() throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        for m in ["decrypt-single","device-single","history-single","history-batch","decrypt-batch","device-batch"] {
            mode = m
            try runCase()
            pump(0.11)
        }
        for scenario in ["other", "same", "unchanged", "device"] {
            try checkCancellation(scenario)
        }
    }
    static func escape(_ target: NSWindow, in win: NSWindow) {
        guard target.sheetParent === win, NSApp.windows.contains(where: { $0 === target }) else {
            preconditionFailure("Refusing to send Esc outside this test window")
        }
        let key = NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime, windowNumber:target.windowNumber, context:nil,
            characters:"\u{1b}", charactersIgnoringModifiers:"\u{1b}", isARepeat:false, keyCode:53)!
        if !target.performKeyEquivalent(with:key) { target.sendEvent(key) }
    }

    static func runCase() throws {
        let domain = "local.ufcheck." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        defer {prefs.removePersistentDomain(forName:domain)}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain,isDirectory:true)
        let folder = root.appendingPathComponent("Library",isDirectory:true)
        try Core.privateDirectory(root)
        defer { try? FileManager.default.removeItem(at:root) }
        try Core.privateDirectory(folder)
        prefs.set(folder.path,forKey:"fallbackIPADownloadDirectory")
        func write(_ name:String, in directory:URL?=nil) throws -> URL {
            let f = (directory ?? root).appendingPathComponent(name + ".ipa").standardizedFileURL
            try Data(("SYNTHETIC " + name).utf8).write(to:f,options:.atomic)
            return f
        }
        func stamp(_ url:URL)->Core.FileStamp {IPAFileFact.readable(url).stamp!}


        let a=try write("First",in:folder), b=try write("Last",in:folder)
        let store=Store(root:root,downloadDefaults:prefs)
        precondition(store.canWriteRecords && store.profiles.isEmpty && store.downloadHistory.entries.isEmpty)
        precondition(store.manualIPAs.isEmpty && store.root == root.resolvingSymlinksInPath())
        let (win, v)=mount(store,prefs)
        defer { win.orderOut(nil);win.contentView=nil }
        pump(0.65)
        var pair=IPASelection()
        for f in [a,b] {pair.add(f,stamp:stamp(f))}
        let isDevice=v.page == .device
        let history = mode.hasPrefix("history")
        let single = mode.hasSuffix("single")
        let entries = [a,b].map { DownloadedIPA(url:$0, appName:"Demo", stamp:stamp($0)) }
        if history {
            precondition(store.updateDownloads { $0 = entries })
            v.refreshIPAReferences()
            wait("verified") { v.verifiedDownloads.count == 2 }
        } else {
            var chosen = pair
            if single { chosen.remove([a]) }
            if isDevice {
                if single { v.deviceSelection = DeviceIPASelection(url:b, stamp:stamp(b)) }
                else { v.deviceLibrary.batch = chosen }
            } else { v.selectedIPAs = chosen }
        }
        pump(0.3)

        func present() -> (TrashRequest, NSWindow) {
            if history {
                v.showDownloads = true
                pump()
                v.confirmTrashDownloads(only: single ? entries[1] : nil)
            } else if single {
                v.trashSingleIPA(b, displayedStamp: stamp(b))
            } else if isDevice {
                v.requestIPATrash(.device(pair))
            } else { v.trashSelectedIPAs() }
            wait("native sheet " + mode) { v.trashRequest != nil && win.attachedSheet != nil }
            pump(0.35)
            guard let request = v.trashRequest, let sheet = win.attachedSheet else {
                preconditionFailure("no stable sheet " + mode)
            }
            precondition(request.items.count == (single ? 1 : 2))
            return (request, sheet)
        }
        let (cancelled, target) = present()
        escape(target, in: win)
        wait("escape " + mode) { v.trashRequest == nil && win.attachedSheet == nil }
        precondition(v.noticeText == nil)
        let (latest, sheet) = present()
        v.cancelTrash(cancelled)
        v.performConfirmedTrash(cancelled)
        precondition(v.trashRequest?.id == latest.id && latest.id != cancelled.id)
        try Data("Externally replaced".utf8).write(to:b,options:.atomic)
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
        wait("auto-dismiss " + mode) { v.trashRequest == nil && win.attachedSheet !== sheet }
        wait("changed notice " + mode) { v.noticeText == ContentView.fileChangedMessage }
        if history { wait("history refreshed") { v.verifiedDownloads.count == 1 } }
        if isDevice && single { wait("discard device selection") { v.deviceSelection == nil } }
        if !history && !single { precondition((isDevice ? v.deviceLibrary.batch : v.selectedIPAs)?.files == [a]) }
        if !history && !isDevice && single { precondition(v.selectedIPAs.files.isEmpty) }
        v.noticeText = nil
        pump(0.35)
        precondition(FileManager.default.fileExists(atPath:a.path) && FileManager.default.fileExists(atPath:b.path))
        print("PASS  Native \(mode) Esc, reopen, stale callbacks, replacement and automatic dismissal")
    }

    // Use the real page listeners and an actual sheet. The test never dispatches
    // an event to the application globally or to another process.
    static func checkCancellation(_ scenario: String) throws {
        let domain = "test.unfairplay.native91." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain, isDirectory: true)
        let folder = root.appendingPathComponent("Library", isDirectory: true)
        try Core.privateDirectory(folder)
        defer { prefs.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: root) }
        prefs.set(folder.path, forKey: "fallbackIPADownloadDirectory")
        let d = folder.appendingPathComponent("D.ipa"), e = folder.appendingPathComponent("E.ipa")
        func write(_ url: URL) throws { try Data(UUID().uuidString.utf8).write(to: url, options: .atomic) }
        try write(d)
        try write(e)
        let store = Store(root: root, downloadDefaults: prefs)
        precondition(store.canWriteRecords && store.profiles.isEmpty)
        mode = scenario == "device" ? "device-single" : "decrypt-single"
        let (window, v) = mount(store, prefs)
        defer { window.orderOut(nil); window.contentView = nil }
        pump(0.6)
        if scenario == "device" {
            v.selectDeviceIPA(e)
            v.deviceLibrary.toggleBatch()
            pump(0.68)
            precondition(v.deviceLibrary.batch != nil && v.deviceSelection == nil)
            print("PASS  Native multi-selection cancels an outstanding device row selection")
            return
        }
        let chosen = scenario == "other" ? d : e
        var selected = IPASelection()
        selected.add(chosen, stamp: IPAFileFact.read(chosen).stamp!)
        v.selectedIPAs = selected
        pump(0.3)
        v.trashSingleIPA(e, displayedStamp: IPAFileFact.read(e).stamp!)
        wait("single preview") { v.trashRequest != nil && window.attachedSheet != nil }
        pump(0.35)
        let sheet = window.attachedSheet!
        if scenario != "unchanged" {
            try write(chosen)
            v.refreshIPAReferences()
            if scenario == "other" { wait("D changed") { v.inputIPAs.isEmpty && v.noticeText != nil } }
        }
        escape(sheet, in: window)
        wait("sheet closed") { v.trashRequest == nil && window.attachedSheet !== sheet }
        pump(0.52)
        if scenario == "other" {
            precondition(v.inputIPAs.isEmpty && v.noticeText == ContentView.fileChangedMessage)
        } else {
            precondition(v.noticeText == nil && window.attachedSheet == nil)
            precondition(v.inputIPAs == (scenario == "unchanged" ? [e] : []))
        }
        v.noticeText = nil
        pump(0.18)
        print("PASS  Native Esc, notice ownership and late reference checks (\(scenario))")
    }
}
