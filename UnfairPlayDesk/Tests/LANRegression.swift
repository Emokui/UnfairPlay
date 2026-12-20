import SwiftUI
import CoreImage
typealias ViewState<Value> = SwiftUI.State<Value>

@main struct LANRegression {
    @MainActor static func main() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).ipa")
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
        }
        let bytes = try Data(contentsOf: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let item = LANItem(url: path, stamp: try Core.fileStamp(path)!)
        guard let address = LANNetwork.addresses().first else { throw DeskError("需要局域网地址") }
        try await Task.sleep(nanoseconds: 10_000_000)
        precondition(setxattr(path.path,"local.unfairplay.lanregression","ok",2,0,0) == 0)
        guard let checked = await item.verifiedFingerprint(), checked != item.fingerprint else {
            throw DeskError("Unable to refresh changed metadata")
        }
        print("PASS  Metadata-only changes revalidated immediately before launch")
        let service = Runner()
        let worker = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DESK_WORKER"]!)
        service.launch(worker.deletingLastPathComponent().appendingPathComponent("lan-share"),
                       ["-ip", address, "-file", path.path, "-stamp", checked], title: "Test")
        defer { if service.busy { service.stop() } }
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
