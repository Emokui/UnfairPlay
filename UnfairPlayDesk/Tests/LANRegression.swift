import SwiftUI
import CoreImage
typealias ViewState<Value> = SwiftUI.State<Value>

@main struct LANRegression {
    @MainActor static func checkPresentation(_ item: LANItem) async throws {
        _ = NSApplication.shared
        let ip = "192.168.1.20"
        let link = "http://192.168.1.20:12345/fixture/demo-this-link-is-for-local-layout-checks-only"
        let expiry = Date().timeIntervalSince1970 + 900
        let transfer = LANReply(link: link, privacy: nil, expires: expiry, failure: nil,
                                stage: 3, clients: ["192.168.1.40": 3, "192.168.1.42": 4], overflow: false)
        let phases: [LANSharePanel.Phase] = [.setup, .checking, .consent("present"), .consent("unknown"),
                                              .sharing(link, expiry), .stopping]
        var sizes = [CGSize]()
        for phase in phases {
            let panel = LANSharePanel(item: item, phase: phase, addresses: [ip], ip: .constant(ip),
                                      notice: "", copied: false, reply: transfer, action: { _ in })
            let view = NSHostingView(rootView: panel.background(Color(nsColor: .windowBackgroundColor)))
            sizes.append(view.fittingSize)
            if case .sharing = phase {
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                defer { window.close() }
                let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                          options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])!
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    window.appearance = NSAppearance(named: appearance)
                    var matched = false
                    for _ in 0..<20 {
                        try await Task.sleep(for: .milliseconds(80))
                        view.layoutSubtreeIfNeeded()
                        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        guard let image = bitmap.cgImage else { continue }
                        let results = detector.features(in: CIImage(cgImage: image))
                        if results.contains(where: { ($0 as? CIQRCodeFeature)?.messageString == link }) {
                            matched = true
                            break
                        }
                    }
                    guard matched else { throw DeskError("无法从一键安装弹窗识别二维码") }
                }
                print("PASS  Compact rendered QR decodes to the correct link in light and dark appearances")
            }
        }
        precondition(sizes[0].width > 0 && sizes[0].height > 0 && sizes.allSatisfy { $0 == sizes[0] })
        precondition(sizes[0].width <= 390 && sizes[0].height <= 405)
        print("PASS  Compact sheet stays the same size for setup, privacy, QR, transfer details and stopping")

        func thumb(_ y: CGFloat, _ height: CGFloat) -> CGRect? {
            AccountScrollList<EmptyView>.thumb(content: CGRect(x: 0, y: y, width: 200, height: height), visible: 216)
        }
        precondition(thumb(0, 216) == nil && thumb(0, 180) == nil)
        precondition(thumb(10, 432)?.minY == 0 && thumb(-216, 432)?.maxY == 216)
        precondition(thumb(-108, 432)?.midY == 108 && thumb(-108, 432)?.width == 6)
        precondition(thumb(-5000, 3200)?.height == 22 && thumb(-5000, 3200)?.maxY == 216)
        typealias ListView = AccountScrollList<EmptyView>
        let middle = thumb(-108, 432)!
        let grab = ListView.grab(at: middle.minY + 7, in: middle)
        precondition(grab == 7 && ListView.grab(at: 0, in: middle) == middle.height / 2)
        precondition(ListView.progress(at: 61, grab: grab, height: middle.height, visible: 216) == 0.5)
        precondition(ListView.progress(at: -10, grab: grab, height: middle.height, visible: 216) == 0)
        precondition(ListView.progress(at: 240, grab: grab, height: middle.height, visible: 216) == 1)
        print("PASS  Account thumb appears only for overflow, retains the grab point and clamps at both ends")
    }

    // Only dispatch events to the in-process test panel. No system pointer movement.
    @MainActor static func checkAccountDrag() async throws {
        var clickedAccount: Int?
        let host = NSHostingView(rootView: AccountScrollList {
            VStack(spacing: 2) {
                ForEach(1...14, id: \.self) { n in
                    Button {
                        clickedAccount = n
                    } label: {
                        HStack {
                            Text("Account \(n)")
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                        }
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }.frame(width: 250, height: 216))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = host
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0.01
        panel.orderBack(nil)
        panel.setFrameOrigin(NSPoint(x: -9000, y: -9000))
        try await Task.sleep(for: .milliseconds(150))

        func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = findScroll(child) { return scroll }
            }
            return nil
        }
        guard let scroll = findScroll(host), let document = scroll.documentView else {
            throw DeskError("未能创建测试账户列表")
        }
        let end = document.frame.height - scroll.contentView.bounds.height
        precondition(end > 0)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
            let point = host.convert(NSPoint(x: x, y: y), to: nil)
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            NSApp.sendEvent(event)
        }
        // Right-edge button clicks just inside content (250 - 14 - 2 = 234) must activate the row button without jumping scroll.
        clickedAccount = nil
        mouse(.leftMouseDown, 234, 180)
        try await Task.sleep(for: .milliseconds(30))
        mouse(.leftMouseUp, 234, 180)
        try await Task.sleep(for: .milliseconds(60))
        precondition(clickedAccount != nil && scroll.contentView.bounds.minY == 0)

        for (x, start, finish, target) in [(CGFloat(246), CGFloat(20), CGFloat(211), end), (239, 165, 4, 0)] {
            mouse(.leftMouseDown, x, start)
            try await Task.sleep(for: .milliseconds(40))
            mouse(.leftMouseDragged, x, 100)
            try await Task.sleep(for: .milliseconds(80))
            let middle = scroll.contentView.bounds.minY
            precondition(middle > 0 && middle < end)
            mouse(.leftMouseDragged, x, finish)
            try await Task.sleep(for: .milliseconds(80))
            mouse(.leftMouseUp, x, finish)
            precondition(abs(scroll.contentView.bounds.minY - target) < 1)
        }
        print("PASS  Mouse dragging from the thumb and its wider hit area reaches both ends of the account list")
    }

    @MainActor static func main() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).ipa")
        let privatePath = path.deletingLastPathComponent().appendingPathComponent("private-\(UUID()).ipa")
        defer {
            try? FileManager.default.removeItem(at: privatePath)
            try? FileManager.default.removeItem(at: path)
        }
        do {
            let root = path.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            let app = root.appendingPathComponent("Payload/Demo.app")
            try FileManager.default.createDirectory(at: app.appendingPathComponent("_CodeSignature"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let info = ["CFBundleIdentifier": "org.example.demo", "CFBundleDisplayName": "演示 + & Demo",
                        "CFBundleExecutable": "Demo", "CFBundlePackageType": "APPL",
                        "CFBundleVersion": "12", "DTPlatformName": "iphoneos"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: app.appendingPathComponent("Info.plist"))
            try Data("test-only".utf8).write(to: app.appendingPathComponent("_CodeSignature/CodeResources"))
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            task.currentDirectoryURL = root
            task.arguments = ["-qr",path.path,"Payload"]
            try task.run()
            task.waitUntilExit()
            precondition(task.terminationStatus == 0)
            let account = ["apple-id": "fixture@example.invalid"]
            try PropertyListSerialization.data(fromPropertyList: account, format: .binary, options: 0)
                .write(to: root.appendingPathComponent("iTunesMetadata.plist"))
            let second = Process()
            second.executableURL = task.executableURL
            second.currentDirectoryURL = root
            second.arguments = ["-qr", privatePath.path, "Payload", "iTunesMetadata.plist"]
            try second.run()
            second.waitUntilExit()
            precondition(second.terminationStatus == 0)
        }
        let bytes = try Data(contentsOf: path)
        let item = LANItem(url: path, stamp: try Core.fileStamp(path)!)
        try await checkPresentation(item)
        try await checkAccountDrag()
        guard let address = LANNetwork.addresses().first else { throw DeskError("需要局域网地址") }
        try await Task.sleep(nanoseconds: 10_000_000)
        precondition(setxattr(path.path,"local.unfairplay.lanregression","ok",2,0,0) == 0)
        guard let checked = await item.verifiedFingerprint(), checked != item.fingerprint else {
            throw DeskError("Unable to refresh changed metadata")
        }
        print("PASS  Metadata-only changes revalidated immediately before launch")
        let service = Runner()
        let worker = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DESK_WORKER"]!)
        let lanTool = worker.deletingLastPathComponent().appendingPathComponent("lan-share")
        let privateStamp = LANItem(url: privatePath, stamp: try Core.fileStamp(privatePath)!).fingerprint
        let privateArgs = ["-ip", address, "-file", privatePath.path, "-stamp", privateStamp]
        defer { if service.busy { service.stop() } }
        for extra in [[], ["-account-consent", checked]] {
            service.launch(lanTool, privateArgs + extra, title: "Privacy check")
            for _ in 0..<100 where service.busy { try await Task.sleep(for: .milliseconds(50)) }
            let warning = LANReply.latest(in: service.log)
            precondition(!service.busy && warning?.privacy == "present" && warning?.link == nil)
            precondition(!service.output.contains("fixture@example.invalid"))
        }
        service.launch(lanTool, privateArgs + ["-account-consent", privateStamp], title: "Confirmed fixture")
        for _ in 0..<100 where service.busy && service.log.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        precondition(service.busy && LANReply.latest(in: service.log)?.link != nil)
        service.stop()
        for _ in 0..<100 where service.busy { try await Task.sleep(for: .milliseconds(50)) }
        precondition(!service.busy)
        print("PASS  No account address or sharing link before confirmation of the exact file")
        service.launch(worker.deletingLastPathComponent().appendingPathComponent("lan-share"),
                       ["-ip", address, "-file", path.path, "-stamp", checked], title: "Test")
        for _ in 0..<100 where service.busy && service.log.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        struct Reply: Decodable { let link: URL; let expires: TimeInterval; let stage: Int }
        let reply = try JSONDecoder().decode(Reply.self, from: Data(service.log.utf8))
        precondition(service.busy && reply.expires - Date().timeIntervalSince1970 > 880)
        print("PASS  File stamp, worker and LAN service")
        guard let qr = LANNetwork.qr(reply.link.absoluteString) else { throw DeskError("需要本机图形服务") }
        let code = CIImage(cgImage: qr)
        let padded = code.composited(over: CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -40, dy: -40)))
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: nil)!
        let observed = detector.features(in: padded).first as? CIQRCodeFeature
        guard observed?.messageString == reply.link.absoluteString else { throw DeskError("QR decode failed") }
        print("PASS  QR generation and decoding")
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 4
        let client = URLSession(configuration: config)
        let (page, _) = try await client.data(from: reply.link)
        let html = String(decoding: page, as: UTF8.self)
        precondition(html.contains("安装到 iPhone") && !html.contains("下载") && !html.contains("file.ipa"))
        precondition(html.components(separatedBy: "<a ").count == 2)
        for removed in ["file.ipa", "manifest.plist", "install.ipa"] {
            let (_, response) = try await client.data(from: reply.link.appendingPathComponent(removed))
            precondition((response as? HTTPURLResponse)?.statusCode == 404)
        }
        print("PASS  Only install action visible and retired routes unavailable")
        let start = html.range(of: "itms-services://?action=download-manifest&amp;url=")!
        let escaped = html[start.upperBound...].prefix { $0 != "\"" }
        let manifest = URLComponents(string: String(escaped).removingPercentEncoding!)!
        precondition(manifest.scheme == "https" && manifest.host == "api.palera.in" && manifest.path == "/genPlist")
        let query = Dictionary(uniqueKeysWithValues: manifest.queryItems!.map { ($0.name,$0.value!) })
        precondition(query["name"] == "演示 + & Demo" && query["bundleid"] == "org.example.demo" && query["version"] == "12")
        let asset = URL(string: query["fetchurl"]!)!
        precondition(asset.host == reply.link.host && asset.port == reply.link.port && !asset.path.contains(reply.link.path))
        print("PASS  Installer URL, metadata, external provider and isolated LAN path")
        func segment(_ start: Int, _ end: Int) async throws -> Data {
            var request = URLRequest(url: asset)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            let (body,response) = try await client.data(for: request)
            precondition((response as? HTTPURLResponse)?.statusCode == 206)
            return body
        }
        let half = bytes.count/2
        let suffix = try await segment(half, bytes.count-1)
        let prefix = try await segment(0,half-1)
        precondition(prefix+suffix == bytes)
        let (download, _) = try await client.data(from: asset)
        precondition(download == bytes)
        print("PASS  Reverse-order split transfer and byte-identical full transfer")
        for _ in 0..<40 where !service.log.contains("\"stage\":4") { try await Task.sleep(nanoseconds: 50_000_000) }
        let stages = try service.log.split(whereSeparator: \.isNewline).map { try JSONDecoder().decode(Reply.self, from: Data($0.utf8)).stage }
        precondition(stages == [1, 2, 3, 4])
        print("PASS  Waiting, page, request and full transfer events")
        let final = LANReply.latest(in: service.log)
        precondition(final?.clients == [address: 4] && final?.failure == nil)
        let mixed = LANReply.latest(in: #"{"clients":{"10.0.0.1":4,"10.0.0.2":3,"10.0.0.3":2},"stage":2}"#)!
        precondition(mixed.message.contains("1/3") && mixed.message.contains("等待请求 1"))
        precondition(mixed.clientDetails.contains("10.0.0.2  已请求"))
        print("PASS  Mixed client status and address details")
        let overflow = LANReply.latest(in: #"{"stage":4,"overflow":true}"#)!
        precondition(overflow.message.contains("无法统计"))
        service.stop()
        for _ in 0..<100 where service.busy { try await Task.sleep(nanoseconds: 50_000_000) }
        precondition(!service.busy)
        do { _ = try await client.data(from: reply.link); fatalError("Service is still active") }
        catch is URLError { print("PASS  Stop invalidates URL") }

        service.launch(worker.deletingLastPathComponent().appendingPathComponent("lan-share"),
                       ["-ip", address, "-file", path.path, "-stamp", checked], title: "Test idle invalidation")
        for _ in 0..<100 where service.busy && service.log.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        guard let link = LANReply.latest(in: service.log)?.link, let url = URL(string: link), service.busy else {
            throw DeskError("Unable to start second session")
        }
        let handle = try FileHandle(forWritingTo: path)
        try handle.write(contentsOf: Data("ZZ".utf8))
        try handle.close()
        let stale = await item.verifiedFingerprint()
        precondition(stale == nil)
        // No HTTP requests here. The Mac must withdraw its own idle QR code.
        for _ in 0..<100 where service.busy { try await Task.sleep(for: .milliseconds(50)) }
        let terminal = LANReply.latest(in: service.log)
        precondition(!service.busy && terminal?.failure != nil && terminal?.link == nil)
        do { _ = try await client.data(from: url); fatalError("Revoked URL is still active") }
        catch is URLError { print("PASS  Offline QR revoked without a subsequent request, server closed") }
    }
}
