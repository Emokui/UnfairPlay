import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import Darwin

struct LANItem: Identifiable {
    let id = UUID()
    let url: URL
    let stamp: Core.FileStamp
    var fingerprint: String {
        "\(stamp.device):\(stamp.inode):\(stamp.size):\(stamp.mode):\(stamp.modifiedSeconds):\(stamp.modifiedNanos):\(stamp.changedSeconds):\(stamp.changedNanos)"
    }
    func verifiedFingerprint() async -> String? {
        await Task.detached(priority: .userInitiated) {
            guard let current = IPAFileFact.readable(url).stamp,
                  stamp.matchesIPA(current) else { return nil as String? }
            return LANItem(url: url, stamp: current).fingerprint
        }.value
    }
}

enum LANNetwork {
    static func addresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let start = first else { return [] }
        defer { freeifaddrs(start) }
        var result = [String]()
        for pointer in sequence(first: start, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  entry.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer)
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4 else { continue }
            if parts[0] == 10 || ip.hasPrefix("192.168.") || ip.hasPrefix("169.254.") ||
                (parts[0] == 172 && (16...31).contains(parts[1])) {
                if !result.contains(ip) { result.append(ip) }
            }
        }
        return result
    }

    private static let qrContext = CIContext()

    static func qr(_ link: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.utf8)
        filter.correctionLevel = "M"
        guard let code = filter.outputImage else { return nil }
        let image = code.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return qrContext.createCGImage(image, from: image.extent)
    }
}

struct LANReply: Decodable {
    let link: String?
    let expires: TimeInterval?
    let failure: String?
    let stage: Int?
    let clients: [String: Int]?
    let overflow: Bool?

    static func latest(in log: String) -> LANReply? {
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            if let value = try? JSONDecoder().decode(Self.self, from: Data(line.utf8)) { return value }
        }
        return nil
    }

    var message: String {
        if let failure { return failure }
        if overflow == true { return "连接地址超过 32 个，无法统计全部传输。请在手机上确认。" }
        if let clients, clients.count > 1 {
            let sent = clients.values.filter { $0 == 4 }.count
            let requested = clients.values.filter { $0 == 3 }.count
            let waiting = clients.count - sent - requested
            return "已完整发送 \(sent)/\(clients.count) · 已请求 \(requested) · 等待请求 \(waiting)"
        }
        switch stage {
        case 2: return "安装页已打开，等待 iPhone 请求 IPA"
        case 3: return "已收到 IPA 请求，请保持窗口开启"
        case 4: return "Mac 已发送完整 IPA，请在 iPhone 确认安装结果"
        default: return "等待扫码 · 链接有效期 15 分钟"
        }
    }

    var clientDetails: String {
        guard let clients else { return "" }
        return clients.keys.sorted().map { address in
            let text = clients[address] == 4 ? "已完整发送" : clients[address] == 3 ? "已请求" : "等待请求"
            return "\(address)  \(text)"
        }.joined(separator: "\n")
    }
}

struct LANShareSheet: View {
    let item: LANItem
    @Environment(\.dismiss) private var dismiss
    @StateObject private var server = Runner()
    @ViewState private var addresses = [String]()
    @ViewState private var ip = ""
    @ViewState private var notice = ""
    @ViewState private var copied = false
    @ViewState private var stopping = false
    @ViewState private var request: UUID?
    private var reply: LANReply? { LANReply.latest(in: server.log) }

    var body: some View {
        VStack(spacing: 16) {
            DeskSheetHeader(symbol: "qrcode", title: "一键安装",
                            message: item.url.lastPathComponent, subtitle: ByteCountFormatter.string(fromByteCount: item.stamp.size, countStyle: .file))
                .lineLimit(2).truncationMode(.middle)
            if server.busy || request != nil {
                if server.busy, let failure = reply?.failure {
                    Text(failure).foregroundStyle(.secondary)
                } else if server.busy, let reply, let link = reply.link, let expires = reply.expires {
                    if let image = LANNetwork.qr(link) {
                        Image(decorative: image, scale: 1).interpolation(.none).resizable()
                            .frame(width: 186, height: 186).padding(22)
                            .background(.white, in: RoundedRectangle(cornerRadius: 16))
                            .accessibilityLabel("一键安装二维码")
                        Text("用 iPhone 扫码，在 Safari 中轻点“安装到 iPhone”")
                            .font(.callout)
                    } else {
                        Text("暂时无法显示二维码。请复制链接，用 iPhone 的 Safari 打开。")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Circle().fill(.green).frame(width: 7, height: 7)
                        Text(ip)
                        Text("· 剩余")
                        Text(Date(timeIntervalSince1970: expires), style: .timer).monospacedDigit().fixedSize()
                    }.font(.caption).foregroundStyle(.secondary)
                    Text(reply.message).font(.callout.weight(.medium)).foregroundStyle(DeskAppearance.accent)
                        .help(reply.clientDetails)
                    if (reply.clients?.count ?? 0) > 1 {
                        ScrollView {
                            Text(reply.clientDetails).font(.caption.monospacedDigit())
                                .frame(maxWidth: .infinity, alignment: .center)
                        }.frame(height: 48)
                    }
                    Text("关闭或到期会中断传输。请保持 Mac 唤醒。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(copied ? "已复制" : "复制链接") {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(link, forType: .string)
                        }
                        Spacer()
                        Button("停止服务") { stop() }.buttonStyle(.borderedProminent)
                    }
                } else {
                    ProgressView().controlSize(.small)
                    Text("正在检查 IPA 并生成安装二维码…")
                    Button("取消") { stop() }
                }
            } else {
                HStack {
                    if addresses.isEmpty {
                        Text("请先连接 Wi-Fi 或以太网").foregroundStyle(.secondary)
                        Spacer()
                    } else {
                        Picker("Mac 地址", selection: $ip) {
                            ForEach(addresses, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    Button { refresh() } label: { Image(systemName: "arrow.clockwise") }.help("刷新局域网地址")
                }
                Text("请让 iPhone 和 Mac 接入同一可信局域网。安装时，api.palera.in 会收到应用名称、标识符、版本和临时局域网地址，用于生成安装清单。IPA 通过未加密的 HTTP 从 Mac 传输。仅限你有权安装的应用。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                if !notice.isEmpty {
                    Text(notice).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("生成安装二维码") { request = UUID() }.buttonStyle(DeskPrimaryButtonStyle())
                        .disabled(ip.isEmpty || !addresses.contains(ip))
                }
            }
        }
        .padding(24).frame(width: 440)
        .onAppear { refresh() }
        .task(id: request) {
            guard let ticket = request else { return }
            let fingerprint = await item.verifiedFingerprint()
            guard !Task.isCancelled, request == ticket else { return }
            request = nil
            guard let fingerprint else {
                notice = "IPA 已变化或无法读取。请关闭窗口并重新选择文件。"
                return
            }
            begin(fingerprint)
        }
        .onDisappear { request = nil; if server.busy { server.stop() } }
    }

    private func refresh() {
        addresses = LANNetwork.addresses()
        if !addresses.contains(ip) { ip = addresses.first ?? "" }
    }
    private func stop() {
        request = nil
        stopping = true
        if server.busy { server.stop() }
    }

    private func begin(_ fingerprint: String) {
        stopping = false
        notice = ""
        copied = false
        let args = ["-ip", ip, "-file", item.url.path, "-stamp", fingerprint]
        server.background = true
        server.launch(Bundle.main.resourceURL!.appendingPathComponent("Tools/lan-share"), args, title: "一键安装") { ok in
            if stopping {
                notice = reply?.link == nil ? "" : "服务已停止，原链接已失效。"
            } else if let error = reply?.failure {
                notice = error
            } else if ok {
                notice = "安装链接已到期。"
            } else {
                notice = "服务已中断，请检查网络和文件权限后重试。"
            }
        }
    }
}
