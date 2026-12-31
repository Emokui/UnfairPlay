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
            let ip = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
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
    let privacy: String?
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

    var clientRows: [String] {
        guard let clients else { return [] }
        return clients.keys.sorted().map { address in
            let text = clients[address] == 4 ? "已完整发送" : clients[address] == 3 ? "已请求" : "等待请求"
            return "\(address)  \(text)"
        }
    }

    var clientDetails: String { clientRows.joined(separator: "\n") }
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
    @ViewState private var consent: (risk: String, fingerprint: String)?
    private var reply: LANReply? { LANReply.latest(in: server.log) }

    private var phase: LANSharePanel.Phase {
        if server.busy {
            if stopping { return .stopping }
            if let reply, reply.failure == nil, let link = reply.link, let expires = reply.expires {
                return .sharing(link, expires)
            }
            return .checking
        }
        if request != nil { return .checking }
        if let consent { return .consent(consent.risk) }
        return .setup
    }

    var body: some View {
        LANSharePanel(item: item, phase: phase, addresses: addresses, ip: $ip,
                      notice: notice, copied: copied, reply: reply, action: handle)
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
            .onDisappear {
                consent = nil
                stop()
            }
    }

    private func handle(_ action: LANSharePanel.Action) {
        switch action {
        case .close: dismiss()
        case .refresh: refresh()
        case .check:
            guard phase == .setup, addresses.contains(ip) else { return }
            notice = ""
            request = UUID()
        case .cancel: consent = nil
        case .approve:
            guard case .consent = phase, let consent else { return }
            self.consent = nil
            begin(consent.fingerprint, confirmed: true)
        case .copy:
            guard case .sharing(let link, _) = phase else { return }
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(link, forType: .string)
        case .stop: stop()
        }
    }

    private func refresh() {
        addresses = LANNetwork.addresses()
        if !addresses.contains(ip) { ip = addresses.first ?? "" }
    }

    private func stop() {
        request = nil
        if server.busy {
            stopping = true
            server.stop()
        }
    }

    private func begin(_ fingerprint: String, confirmed: Bool = false) {
        stopping = false
        notice = ""
        copied = false
        var args = ["-ip", ip, "-file", item.url.path, "-stamp", fingerprint]
        if confirmed { args += ["-account-consent", fingerprint] }
        server.background = true
        server.launch(Bundle.main.resourceURL!.appendingPathComponent("Tools/lan-share"), args, title: "一键安装") { ok in
            if stopping {
                notice = reply?.link == nil ? "" : "服务已停止，原链接已失效。"
            } else if ok, let risk = reply?.privacy {
                consent = (risk, fingerprint)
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

// Only the contents fade. A new client or transfer progress never replaces the QR view.
struct LANSharePanel: View {
    enum Phase: Equatable {
        case setup, checking, consent(String), sharing(String, TimeInterval), stopping
    }
    enum Action { case close, refresh, check, cancel, approve, copy, stop }

    let item: LANItem
    let phase: Phase
    let addresses: [String]
    @Binding var ip: String
    let notice: String
    let copied: Bool
    let reply: LANReply?
    let action: (Action) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "qrcode").font(.system(size: 19, weight: .medium))
                    .foregroundStyle(DeskAppearance.accent).frame(width: 36, height: 36)
                    .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("一键安装").font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        if case .sharing(_, let expires) = phase {
                            Circle().fill(.green).frame(width: 6, height: 6)
                            Text(ip)
                            Text("· 剩余")
                            Text(Date(timeIntervalSince1970: expires), style: .timer).monospacedDigit().fixedSize()
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            .help(item.url.lastPathComponent)
                        Text(ByteCountFormatter.string(fromByteCount: item.stamp.size, countStyle: .file))
                            .fixedSize()
                    }.font(.callout).foregroundStyle(.secondary)
                }
            }
            Divider()
            ZStack {
                switch phase {
                case .setup: setup
                case .consent(let risk): warning(risk)
                case .checking, .stopping:
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text(phase == .stopping ? "正在停止服务…" : "正在检查 IPA 并生成安装二维码…")
                            .foregroundStyle(.secondary)
                    }
                case .sharing(let link, _):
                    sharing(link).transition(.asymmetric(insertion: .opacity, removal: .identity))
                }
            }
            .frame(maxWidth: .infinity).frame(height: 270)
            .animation(reduceMotion || phase == .stopping ? nil : .easeInOut(duration: 0.16), value: phase)
            Divider()
            controls.frame(height: 32)
        }
        .padding(.horizontal, 16).padding(.vertical, 14).frame(width: 388)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if addresses.isEmpty {
                    Text("请先连接 Wi-Fi 或以太网").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Picker("Mac 地址", selection: $ip) {
                        ForEach(addresses, id: \.self) { Text($0).tag($0) }
                    }
                }
                Button { action(.refresh) } label: { Image(systemName: "arrow.clockwise") }
                    .help("刷新局域网地址").accessibilityLabel("刷新局域网地址")
            }
            VStack(alignment: .leading, spacing: 8) {
                Label("请让 iPhone 和 Mac 连接同一个可信局域网", systemImage: "wifi")
                    .font(.body.weight(.medium))
                Text("仅安装你有权使用的应用。接收方会获得完整 IPA，文件可能包含 Apple ID 邮箱。IPA 通过未加密的 HTTP 传输。")
                Text("api.palera.in 会收到应用名称、标识符、版本和临时局域网地址，用于生成安装清单。")
            }
            .font(.callout).foregroundStyle(.secondary).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            if !notice.isEmpty {
                ViewThatFits(in: .vertical) {
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                    ScrollView { Text(notice).frame(maxWidth: .infinity, alignment: .leading) }
                }.font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func warning(_ risk: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "hand.raised.fill").font(.system(size: 22))
                .foregroundStyle(.orange).frame(width: 46, height: 46)
                .background(.orange.opacity(0.12), in: Circle()).accessibilityHidden(true)
            Text("确认分享完整 IPA？").font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(risk == "present" ? "检测到账户信息。接收方可能看到你的 Apple ID 邮箱。"
                 : "无法确认文件是否包含账户信息。接收方可能看到你的 Apple ID 邮箱。")
                .frame(maxWidth: 310).lineSpacing(3)
            Text("请仅向可信设备分享。").foregroundStyle(.secondary)
            // Keep approval away from the previous Generate button, including on a double click.
            Button("继续分享") { action(.approve) }.buttonStyle(DeskPrimaryButtonStyle(compact: true))
        }.multilineTextAlignment(.center)
    }

    private func sharing(_ link: String) -> some View {
        VStack(spacing: 4) {
            LANShareCode(link: link)
            Text("用 iPhone 扫码，在 Safari 中轻点“安装到 iPhone”").font(.callout)
            if let reply {
                Text(reply.message).font(.callout.weight(.medium)).foregroundStyle(DeskAppearance.accent)
                    .help(reply.clientDetails)
                if (reply.clients?.count ?? 0) > 1 {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(reply.clientRows, id: \.self) { row in
                                Text(row).font(.caption.monospacedDigit()).frame(height: 14)
                            }
                        }.frame(maxWidth: .infinity)
                    }.frame(height: 42)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .multilineTextAlignment(.center)
    }

    private var controls: some View {
        HStack {
            switch phase {
            case .setup:
                Button("关闭") { action(.close) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("生成安装二维码") { action(.check) }.buttonStyle(DeskPrimaryButtonStyle(compact: true))
                    .disabled(ip.isEmpty || !addresses.contains(ip))
            case .consent:
                Button("取消") { action(.cancel) }.keyboardShortcut(.cancelAction)
                Spacer()
            case .checking:
                Button("取消") { action(.stop) }.keyboardShortcut(.cancelAction)
                Spacer()
            case .stopping:
                Button("正在停止…") {}.disabled(true)
                Spacer()
            case .sharing:
                Button(copied ? "已复制" : "复制链接") { action(.copy) }
                Spacer()
                Text("关闭或到期会中断传输\n请保持 Mac 唤醒")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer()
                Button("停止服务") { action(.stop) }.buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct LANShareCode: View {
    let link: String
    @ViewState private var image: CGImage?
    @ViewState private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).interpolation(.none).resizable()
                    .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("一键安装二维码")
            } else if failed {
                Text("暂时无法显示二维码。请复制链接，用 iPhone 的 Safari 打开。").font(.callout)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 186, height: 186)
        .task(id: link) {
            image = nil
            failed = false
            let value = await Task.detached(priority: .userInitiated) { [link] in LANNetwork.qr(link) }.value
            guard !Task.isCancelled else { return }
            image = value
            failed = value == nil
        }
    }
}
