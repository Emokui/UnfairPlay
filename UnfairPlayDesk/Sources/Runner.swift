import Foundation
import Combine
import Darwin

enum InputPrompt: Hashable {
    case account, password, verification, verificationRetry, verificationChoice, passphrase

    var isVerification: Bool { self == .verification || self == .verificationRetry }

    static func match(_ line: String) -> Self? {
        let text = line.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasSuffix("enter apple id (email address or phone number):") { return .account }
        if text.hasSuffix("password:") { return .password }
        if text.hasSuffix("invalid 2fa code, please try again:") { return .verificationRetry }
        if text.hasSuffix("enter 2fa code:") { return .verification }
        if text.hasSuffix("if you received a code, enter it or leave blank:") { return .verificationChoice }
        if text.contains("enter passphrase to unlock") && text.hasSuffix(":") { return .passphrase }
        return nil
    }

    var title: String {
        switch self {
        case .account: "Apple ID"
        case .password: "Apple 账户密码"
        case .verification: "双重认证验证码"
        case .verificationRetry: "验证码无效，请重新输入"
        case .verificationChoice: "登录未确认"
        case .passphrase: "凭据库解锁口令"
        }
    }
}

struct ComponentStatus {
    private(set) var lastSuccess: Date?
    private(set) var ready = false
    private(set) var failed = false
    private(set) var detail: String?
    private(set) var text = "尚未预下载"

    mutating func finish(success: Bool, cancelled: Bool = false, hint: String? = nil) {
        ready = success
        failed = !success && !cancelled
        detail = failed ? hint : nil
        if success { lastSuccess = Date() }
        text = success ? "组件已就绪" : (cancelled ? "准备已停止" : "组件准备未完成")
    }
}

@MainActor
final class Runner: ObservableObject {
    struct LoginBinding {
        let prepare: @MainActor (Core.SessionRefresh) throws -> Void
        let finish: @MainActor (Core.SessionRefresh, Bool, Bool) throws -> Void
    }
    private struct BatchFailureSnapshot {
        var diagnostic: TaskDiagnostic
        var output: String
        var log: String
        var secrets: [String]
    }

    private(set) static var active: [UUID: Runner] = [:]
    let id = UUID()
    @Published var busy = false
    @Published var log = "操作结果会显示在这里。"
    @Published var title = "就绪"
    @Published private(set) var inputPrompt: InputPrompt?
    @Published private(set) var promptSequence = 0
    private(set) var lastReplyAt: Date = .distantPast
    var canReply: Bool { inputPrompt != nil }
    @Published var hint: String?
    @Published var progress: Double?
    @Published private(set) var downloadSize: String?
    @Published private(set) var componentSteps: String?
    private var componentFraction: Double?
    @Published private(set) var componentsReady = false
    @Published private(set) var awaitingResume = false
    private var receivedCounters = false
    var preparingComponents: Bool { busy && componentFraction != nil && !componentsReady }

    var downloadActionLabel: String {
        if awaitingResume { return "正在续传…" }
        if downloadSize != nil { return percentage.map { "下载中 \($0)" } ?? "正在下载…" }
        if preparingComponents { return percentage.map { "准备组件 \($0)" } ?? "准备组件…" }
        if let percentage, !receivedCounters { return "处理中 \(percentage)" }
        if title.contains("保存") { return "正在保存…" }
        if saving || title.contains("整理") { return "正在整理…" }
        return "正在准备…"
    }

    var percentage: String? {
        guard let progress else { return nil }
        let value = progress >= 1 ? 100 : min(99, Int((progress * 100).rounded()))
        return "\(value)%"
    }

    private func updateProgress(_ phase: String, _ json: [String: Any]) {
        func counter(_ key: String) -> Double? {
            guard let value = json[key] as? Double, value.isFinite,
                  value >= -1, value < Double(Int64.max) else { return nil }
            return value
        }
        let done = counter("completed").map { max(0, $0) }
        let total = counter("total")
        let reconnecting = title.contains("续传") || title.contains("重试") || title.contains("中断")
            || (awaitingResume && (title.contains("连接") || title.contains("等待")))
        if phase == "stage", downloadSize != nil, reconnecting {
            if !awaitingResume, let last = downloadSize { downloadSize = "上次 " + last }
            awaitingResume = true
            return
        }
        awaitingResume = false
        downloadSize = nil
        if phase == "components" {
            if let done, let total, total > 0 {
                receivedCounters = true
                progress = min(1, max(0, done / total))
                componentSteps = "\(Int(done))/\(Int(total))"
                componentFraction = done < total ? progress : nil
                componentsReady = done >= total
            } else if componentFraction == nil {
                receivedCounters = false
                progress = nil
            }
            return
        }
        // Indexing, network speed and retries are details within the current step.
        if let componentFraction, phase == "transfer" || phase == "stage" {
            progress = componentFraction
            return
        }
        componentFraction = nil
        progress = nil
        receivedCounters = false
        guard phase != "stage", let done, let total else { return }
        receivedCounters = total > 0 || phase == "download"
        if total > 0 { progress = min(1, max(0, done / total)) }
        if phase == "download" {
            let received = ByteCountFormatter.string(fromByteCount: Int64(done), countStyle: .file)
            let size = total > 0 ? ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file) : nil
            downloadSize = size.map { "\(received) / \($0)" } ?? "已下载 \(received)"
            title = "正在下载 IPA"
        } else if total > 0 {
            title += " (\(Int(done))/\(Int(total)))"
        }
    }
    @Published var currentLine = ""
    var output = ""
    private(set) var sessionRefresh: Core.SessionRefresh?
    private var bindLogin: LoginBinding?
    private var proposedLogin: Core.SessionRefresh?
    private var sessionCommitted = false
    private(set) var loginBindingError: String?
    private(set) var confirmedLogin: String?
    private var diagnostic: TaskDiagnostic?
    private var diagnosticSecrets: [String] = []
    private var diagnosticPhase = ""
    private var batchFailure: BatchFailureSnapshot?
    var process: Process?
    private var sessionKeyChannel: SessionKeyChannel?
    var master: Int32 = -1
    var outputHandle: FileHandle?
    var finished: (@MainActor (Bool) -> Void)?
    var cancelled = false
    var privileged = false
    var saving = false
    private var holdsCompletion = false
    private var batchID: UUID?
    var background = false
    var pendingBytes = Data()
    private var pendingCR = false
    private var submittedPromptLine: String?
    private var generation = UUID()
    private var progressBuffer = ""
    private let verify: @MainActor () async throws -> Void
    init(verify: @escaping @MainActor () async throws -> Void = { try await Core.bundleVerification.value }) { self.verify = verify }
    var worker: URL {
        #if DESK_TESTING
        return URL(fileURLWithPath: ProcessInfo.processInfo.environment["DESK_WORKER"]!)
        #else
        return Bundle.main.resourceURL!.appendingPathComponent("Tools/worker")
        #endif
    }
    func launch(
        _ url: URL,
        _ args: [String],
        title: String,
        privileged: Bool = false,
        holdsCompletion: Bool = false,
        sessionAccount: UUID? = nil,
        deletingSession: Bool = false,
        batchID: UUID? = nil,
        privateNames: [String] = [],
        bindLogin: LoginBinding? = nil,
        done: (@MainActor (Bool) -> Void)? = nil
    ) {
        if let batchID {
            guard self.batchID == batchID, !saving, process == nil, !cancelled else { done?(false); return }
        } else {
            guard !busy else { return }
            batchFailure = nil
        }
        generation = UUID()
        sessionRefresh = nil
        self.bindLogin = bindLogin
        proposedLogin = nil
        sessionCommitted = false
        loginBindingError = nil
        confirmedLogin = nil
        diagnostic = TaskDiagnostic(title: title, tool: url.lastPathComponent)
        let names = privateNames.filter { !$0.isEmpty }
        diagnosticSecrets = batchID == nil ? names : Array(Set(diagnosticSecrets + names))
        diagnosticPhase = ""
        componentFraction = nil; componentSteps = nil; downloadSize = nil
        componentsReady = false; awaitingResume = false; receivedCounters = false
        diagnostic?.stage("校验应用组件")
        let token = generation
        self.title = title; hint = nil; log = ""; output = ""; currentLine = ""; progress = nil; progressBuffer = ""; pendingBytes = Data(); pendingCR = false; submittedPromptLine = nil
        finished = done; self.privileged = privileged; self.holdsCompletion = holdsCompletion && done != nil; cancelled = false
        busy = true; inputPrompt = nil; Runner.active[id] = self
        Task { @MainActor in
            do { try await verify() }
            catch { failLaunch(error.localizedDescription, itemTitle: title); return }
            if cancelled {
                updateCompletionState()
                self.title = "操作已取消"
                diagnostic?.finish("已取消")
                let callback = finished; finished = nil; callback?(false); return
            }
            startProcess(url, args, itemTitle: title, token: token, sessionAccount: sessionAccount, deletingSession: deletingSession)
        }
    }
    private func startProcess(_ url: URL, _ args: [String], itemTitle: String, token: UUID, sessionAccount: UUID?, deletingSession: Bool) {
        diagnostic?.stage("启动任务")
        let task = Process(); task.executableURL = worker
        let channel: SessionKeyChannel?
        do { channel = try sessionAccount.map { _ in try SessionKeyChannel() } }
        catch { failLaunch(error.localizedDescription, itemTitle: itemTitle); return }
        let channelOption = channel == nil ? [] : ["--session-channel"]
        let toolOptions = channel == nil ? [] : ["--desk-session-fd", "3"]
        task.arguments = ["--parent", String(getpid())] + channelOption + [url.path] + toolOptions + args
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb"; environment["NO_COLOR"] = "1"
        task.environment = environment
        var primary: Int32 = -1, secondary: Int32 = -1
        guard openpty(&primary, &secondary, nil, nil, nil) == 0 else { failLaunch("无法创建交互终端。", itemTitle: itemTitle); return }
        var attr = termios()
        guard tcgetattr(secondary, &attr) == 0 else { close(primary); close(secondary); failLaunch("无法配置交互终端。", itemTitle: itemTitle); return }
        attr.c_lflag &= ~tcflag_t(ECHO | ECHONL)
        guard tcsetattr(secondary, TCSANOW, &attr) == 0 else { close(primary); close(secondary); failLaunch("无法关闭输入回显。", itemTitle: itemTitle); return }
        let flags = fcntl(primary, F_GETFL)
        guard flags >= 0, fcntl(primary, F_SETFL, flags | O_NONBLOCK) == 0 else { close(primary); close(secondary); failLaunch("无法配置非阻塞终端。", itemTitle: itemTitle); return }
        let slave = FileHandle(fileDescriptor: secondary, closeOnDealloc: true)
        let reader = FileHandle(fileDescriptor: primary, closeOnDealloc: true)
        master = primary; outputHandle = reader
        task.standardInput = channel?.child ?? slave; task.standardOutput = slave; task.standardError = slave
        // Serialize nonblocking reads with the final drain. Every accepted chunk is
        // queued on the main actor before completion, even when the child exits immediately.
        let descriptor = primary
        let outputQueue = DispatchQueue(label: "local.unfairplay.desk.terminal")
        reader.readabilityHandler = { [weak self] handle in
            let eof = outputQueue.sync { [weak self] in
                var bytes = [UInt8](repeating: 0, count: 8192)
                let count = read(descriptor, &bytes, bytes.count)
                guard count > 0 else { return count == 0 || errno == EIO }
                let data = Data(bytes.prefix(count))
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, self.outputHandle === handle else { return }
                    self.receive(data)
                }
                return false
            }
            if eof { handle.readabilityHandler = nil }
        }
        task.terminationHandler = { [weak self] process in
            channel?.cancel()
            reader.readabilityHandler = nil
            outputQueue.async { [weak self] in
                var bytes = [UInt8](repeating: 0, count: 8192)
                while true {
                    let count = read(descriptor, &bytes, bytes.count)
                    if count < 0 && errno == EINTR { continue }
                    if count <= 0 { break }
                    let data = Data(bytes.prefix(count))
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == token, self.outputHandle === reader else { return }
                        self.receive(data)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, self.process === process else { return }
                    self.finishProcess(process, tool: url, itemTitle: itemTitle)
                }
            }
        }
        do {
            try task.run(); try? slave.close()
            sessionKeyChannel = channel
            if let channel, let sessionAccount {
                channel.serve(account: sessionAccount, deleting: deletingSession)
            }
            process = task; busy = true; inputPrompt = nil; Runner.active[id] = self
        } catch {
            reader.readabilityHandler = nil; try? slave.close(); try? reader.close()
            outputHandle = nil; master = -1; failLaunch(error.localizedDescription, itemTitle: itemTitle)
        }
    }

    private func finishProcess(_ process: Process, tool url: URL, itemTitle: String) {
        if !pendingBytes.isEmpty { append(String(decoding: pendingBytes, as: UTF8.self)); pendingBytes = Data() }
        var ok = process.terminationStatus == 0 && !cancelled
        if let event = proposedLogin, let binding = bindLogin {
            let complete = ok && sessionCommitted && Core.email(in: output) == event.email
            do {
                try binding.finish(event, sessionCommitted, complete)
                if complete { confirmedLogin = event.email }
            } catch {
                loginBindingError = error.localizedDescription
            }
            ok = complete && loginBindingError == nil
            proposedLogin = nil
        } else if bindLogin != nil {
            ok = false
        }
        diagnostic?.finish(cancelled ? "已取消" : ok ? "成功" : "失败",
                           exitStatus: process.terminationStatus, signalled: process.terminationReason == .uncaughtSignal)
        if ok && holdsCompletion { diagnostic?.resume() }
        updateCompletionState()
        inputPrompt = nil; master = -1
        outputHandle = nil; self.process = nil; sessionKeyChannel = nil
        let cancelledTitle = url.lastPathComponent == "ios-sync" ? "已停止设备任务，请在设备上核对结果" : "操作已取消"
        title = cancelled ? cancelledTitle : ok ? "操作完成" : "操作失败"
        hint = ok || cancelled ? nil : Core.errorHint(output, privileged: privileged)
        downloadSize = nil; componentFraction = nil
        awaitingResume = false
        if ok && holdsCompletion {
            progress = nil
            title = "正在完成任务"
        } else if ok { progress = 1 }
        else if !cancelled { captureBatchFailure(itemTitle: itemTitle) }
        let callback = finished; finished = nil
        callback?(ok)
    }

    func failLaunch(_ reason: String, itemTitle: String? = nil) {
        diagnostic?.finish("启动失败")
        log = reason; output = reason; title = "启动失败"; hint = reason; inputPrompt = nil
        captureBatchFailure(itemTitle: itemTitle ?? title, detail: reason)
        updateCompletionState()
        let callback = finished; finished = nil; callback?(false)
    }
    private func updateCompletionState() {
        bindLogin = nil
        saving = holdsCompletion
        busy = holdsCompletion || batchID != nil
        if !busy { Runner.active.removeValue(forKey: id) }
    }
    func receive(_ data: Data) {
        pendingBytes.append(data)
        // Keep an incomplete UTF-8 suffix for the next read, rather than corrupting Chinese text.
        for retained in 0...min(3, pendingBytes.count) {
            let end = pendingBytes.count - retained
            if let text = String(data: pendingBytes.prefix(end), encoding: .utf8) {
                pendingBytes = Data(pendingBytes.suffix(retained)); append(text); return
            }
        }
        append(String(decoding: pendingBytes, as: UTF8.self)); pendingBytes = Data()
    }
    // Called on the main queue while the child holds new credentials in memory.
    // Only a successful identity check and registry write can release the commit.
    private func confirmLogin(_ event: [String: Any], challenge: String) {
        guard let bindLogin, proposedLogin == nil, loginBindingError == nil, master >= 0, !cancelled else { return }
        var answer = "reject"
        do {
            guard (16...128).contains(challenge.utf8.count),
                  challenge.utf8.allSatisfy({ (65...90).contains($0) || (50...55).contains($0) }),
                  let email = (event["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !email.isEmpty else { throw DeskError("未能验证登录账户身份。") }
            let proposed: Core.SessionRefresh = (email, event["storeFront"] as? String, event["storeFrontCountry"] as? String)
            try bindLogin.prepare(proposed)
            proposedLogin = proposed
            answer = "commit-" + challenge
        } catch {
            loginBindingError = error.localizedDescription
        }
        let data = Data((answer + "\n").utf8)
        if data.withUnsafeBytes({ write(master, $0.baseAddress, $0.count) }) != data.count { stop() }
    }
    func append(_ chunk: String) {
        let clean = chunk.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[a-zA-Z]", with: "", options: .regularExpression)
        // Include a partial progress line split between two pipe reads.
        var textProgress = pendingCR || currentLine.count > 64 ? clean : currentLine + clean
        progressBuffer += clean
        while let end = progressBuffer.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
            let line = String(progressBuffer[..<end])
            progressBuffer.removeSubrange(...end)
            // Session changes are task state, independent of the bounded display log.
            if line.contains("sessionRefreshed"), let event = Core.refreshedSession(in: line) {
                sessionRefresh = event
            }
            guard let start = line.firstIndex(of: "{"),
               let data = String(line[start...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            if proposedLogin != nil, json["loginCommitted"] as? Bool == true {
                sessionCommitted = true
                continue
            }
            if let challenge = json["loginReady"] as? String {
                confirmLogin(json, challenge: challenge)
                continue
            }
            if let message = json["message"] as? String,
               json["phase"] != nil || message.hasPrefix("正在") || message.hasPrefix("首次准备：") || message.hasPrefix("已提取认证组件") || message == "已复用认证组件缓存" || message == "认证组件准备完成，正在验证 Apple 账户" {
                title = message
                if message == "已复用认证组件缓存" || message.hasPrefix("认证组件准备完成") {
                    componentsReady = true
                    progress = nil
                    componentFraction = nil
                }
                if let phase = json["phase"] as? String {
                    if phase == "stage" || phase != diagnosticPhase { diagnostic?.stage(message) }
                    diagnosticPhase = phase
                } else { diagnostic?.stage(message) }
                if let phase = json["phase"] as? String {
                    textProgress = progressBuffer
                    updateProgress(phase, json)
                }
            }
        }
        // Drop stale terminal percentages, while retaining a split JSON record.
        if let start = progressBuffer.firstIndex(of: "{") { progressBuffer = String(progressBuffer[start...]) }
        else if progressBuffer.utf8.count > 8192 { progressBuffer = String(progressBuffer.suffix(4096)) }
        output += clean
        if output.count > 200000 { output = Self.trimmedSuffix(output, limit: 150000) }
        var history = log, line = currentLine
        for c in clean.replacingOccurrences(of: "\r\n", with: "\n") {
            if c == "\r" { pendingCR = true }
            else if c == "\n" { history += line + "\n"; line = ""; pendingCR = false }
            else {
                if pendingCR { line = ""; pendingCR = false }
                line.append(c)
            }
        }
        log = history.count > 40000 ? Self.trimmedSuffix(history, limit: 30000) : history
        currentLine = line.count > 8000 ? String(line.suffix(8000)) : line
        let prompt = InputPrompt.match(currentLine)
        if currentLine != submittedPromptLine || clean.contains("\n") || clean.contains("\r") { submittedPromptLine = nil }
        let next = busy && !privileged && !cancelled && master >= 0 && submittedPromptLine == nil ? prompt : nil
        if inputPrompt != next {
            if next != nil { promptSequence += 1 }
            inputPrompt = next
        }
        if let prompt, submittedPromptLine == nil {
            switch prompt {
            case .verificationChoice: title = "等待确认登录"
            case .verificationRetry: title = "验证码无效，等待重新输入"
            default: title = "等待输入" + prompt.title
            }
        }
        if clean.contains("%"), !receivedCounters, !awaitingResume,
           let range = textProgress.range(of: #"(?m)(?:^|[\r\n])[ \t]*(?:(?:downloading|下载中)[ \t]+)?[0-9]{1,3}%"#,
                                          options: [.regularExpression, .backwards, .caseInsensitive]),
           let number = Double(textProgress[range].dropLast().split(whereSeparator: { !$0.isNumber }).last ?? ""),
           number <= 100 {
            progress = number / 100
        }
    }
    func reply(_ value: String) {
        guard canReply, master >= 0 else { return }
        let prompt = inputPrompt
        if prompt != .account, !value.isEmpty { diagnosticSecrets.append(value) }
        let data = Data((value + "\n").utf8)
        let written = data.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
        guard written == data.count else { stop(); return }
        submittedPromptLine = currentLine
        lastReplyAt = Date()
        inputPrompt = nil
        switch prompt {
        case .verification, .verificationRetry, .verificationChoice: recordStage("正在提交 Apple 验证信息")
        case .password: recordStage("正在验证 Apple 账户")
        case .account: recordStage("正在提交 Apple ID")
        case .passphrase: recordStage("正在解锁凭据库")
        case nil: break
        }
    }
    struct TrashOutcome: Sendable {
        let removed: Set<String>
        let failures: [String]
        let present: [String: Core.FileStamp]
    }

    func trashFiles(_ files: [URL], expected: [String: Core.FileStamp],
                    move: (@Sendable (URL) throws -> Void)? = nil) async -> Result<TrashOutcome, Error> {
        let result = await fileWork("正在将 IPA 移到废纸篓…", privateFiles: files) {
            let outcome: (removed: Set<String>, failures: [String])
            if let move { outcome = Core.recycleIPAs(files, expected: expected, move: move) }
            else { outcome = Core.recycleIPAs(files, expected: expected) }
            // An earlier item may already have been put back while the last
            // move was pending. Read after all moves, off the main actor.
            var present = [String: Core.FileStamp]()
            for path in outcome.removed {
                present[path] = IPAFileFact.read(URL(fileURLWithPath: path, isDirectory: false)).stamp
            }
            return TrashOutcome(removed: outcome.removed, failures: outcome.failures, present: present)
        }
        if case .success(let outcome) = result {
            let count = outcome.removed.count
            let summary = "已移走 \(count) 份，未移走 \(outcome.failures.count) 份"
            let status = outcome.failures.isEmpty ? "成功" : (count == 0 ? "失败" : "部分完成")
            diagnostic?.stage(summary)
            diagnostic?.finish(status)
            title = summary
            output = ([summary] + outcome.failures).joined(separator: "\n")
        }
        return result
    }

    func protectDiagnosticFile(_ file: URL) {
        for value in [file.path, file.lastPathComponent] where !value.isEmpty && !diagnosticSecrets.contains(value) {
            diagnosticSecrets.append(value)
        }
    }

    func fileWork<T: Sendable>(_ title: String, preserveFailure: Bool = false, privateFiles: [URL] = [],
                               operation: @escaping @Sendable () throws -> T) async -> Result<T, Error> {
        let hadPriorFailure = busy && diagnostic?.hasFailedResult == true
        let previousTitle = self.title
        let previousHint = self.hint
        if !busy {
            batchFailure = nil
            diagnostic = TaskDiagnostic(title: title, tool: "文件操作")
            sessionRefresh = nil
            diagnosticSecrets = privateFiles.flatMap { [$0.path, $0.lastPathComponent] }
            output = ""; log = ""
        } else {
            for file in privateFiles { protectDiagnosticFile(file) }
        }
        if holdsCompletion && !preserveFailure { diagnostic?.resume() }
        diagnostic?.stage(title)
        busy = true; saving = true; inputPrompt = nil; self.title = title; progress = nil
        if !(preserveFailure && hadPriorFailure) { hint = nil }
        Runner.active[id] = self
        let result = await Task.detached(priority: .userInitiated) { Result { try operation() } }.value
        updateCompletionState()
        switch result {
        case .success:
            if preserveFailure && hadPriorFailure {
                self.title = previousTitle
                self.hint = previousHint
            } else {
                self.title = holdsCompletion ? "正在完成任务" : "操作完成"
                if !holdsCompletion { diagnostic?.finish("成功") }
            }
        case .failure(let error):
            for file in (error as? DeskError)?.privateFiles ?? [] { protectDiagnosticFile(file) }
            self.title = "操作失败"
            if output.isEmpty { output = error.localizedDescription }
            if log.isEmpty { log = error.localizedDescription + "\n" }
            diagnostic?.finish("失败")
        }
        return result
    }
    func beginBatch(_ title: String, tool: String = "unfairplay", files: [URL] = []) -> UUID? {
        guard !busy else { return nil }
        let token = UUID()
        batchID = token
        sessionRefresh = nil
        self.title = title
        var initial = TaskDiagnostic(title: title, tool: tool)
        initial.stage("准备任务")
        diagnostic = initial
        batchFailure = nil
        // Pin even unusual filenames (quotes, newlines) for every task in the batch.
        diagnosticSecrets = files.flatMap { [$0.path, $0.lastPathComponent] }
        diagnosticPhase = ""
        componentFraction = nil; componentSteps = nil; downloadSize = nil
        componentsReady = false; awaitingResume = false; receivedCounters = false
        output = ""; log = ""; currentLine = ""
        cancelled = false; privileged = false; saving = false; inputPrompt = nil; progress = nil; hint = nil
        busy = true
        Runner.active[id] = self
        return token
    }
    func recordBatchFailure(_ stepTitle: String, detail: String) {
        if batchID != nil {
            if diagnostic == nil {
                diagnostic = TaskDiagnostic(title: stepTitle, tool: "unfairplay")
            }
            diagnostic?.stage(stepTitle)
            diagnostic?.finish("失败")
            title = "操作失败"
            hint = detail
            output = output.isEmpty ? detail : Self.trimmedSuffix(output + "\n" + detail, limit: 150000)
            log = log.isEmpty ? detail + "\n" : Self.trimmedSuffix(log + (log.hasSuffix("\n") ? "" : "\n") + detail + "\n", limit: 30000)
            captureBatchFailure(itemTitle: stepTitle, detail: detail)
        } else {
            if diagnostic == nil {
                diagnostic = TaskDiagnostic(title: stepTitle, tool: "UnfairPlay")
            }
            diagnostic?.stage(stepTitle)
            diagnostic?.finish("失败")
            if output.isEmpty { output = detail }
            if log.isEmpty { log = detail + "\n" }
        }
    }
    func markDiagnosticFailure(_ stageName: String? = nil, detail: String? = nil) {
        if let stageName, !stageName.isEmpty { diagnostic?.stage(stageName) }
        diagnostic?.finish("失败")
        if let detail, !detail.isEmpty, output.isEmpty { output = detail }
    }
    func finishBatch(_ token: UUID) {
        guard batchID == token, process == nil else { return }
        if cancelled {
            if diagnostic?.result != "已取消" { diagnostic?.finish("已取消") }
        } else if let failure = batchFailure {
            diagnostic = failure.diagnostic
            output = failure.output
            log = failure.log
            for secret in failure.secrets where !diagnosticSecrets.contains(secret) {
                diagnosticSecrets.append(secret)
            }
            title = "操作失败"
        } else if diagnostic?.hasFailedResult != true {
            diagnostic?.finish("成功")
        }
        batchFailure = nil
        batchID = nil
        holdsCompletion = false
        updateCompletionState()
    }
    func abandonSave() {
        title = "已放弃保存结果"
        diagnostic?.finish("已取消")
    }

    func finishCompletion() {
        guard holdsCompletion else { return }
        if diagnostic?.result == "运行中" {
            diagnostic?.finish(cancelled ? "已取消" : "成功")
            if title == "正在完成任务" { title = cancelled ? "操作已取消" : "操作完成" }
        }
        holdsCompletion = false
        updateCompletionState()
    }
    func saveFile(_ operation: @escaping @Sendable () throws -> Void) async -> Result<Void, Error> {
        await saveResult(operation)
    }
    // Protect the requested name even if the write fails. A retry or automatic
    // conflict resolution can also produce a different final filename.
    func savePublication(to destination: URL,
                         _ operation: @escaping @Sendable () throws -> Core.Publication) async -> Result<Core.Publication, Error> {
        let result = await saveResult(privateFiles: [destination], operation)
        if case .success(let publication) = result { protectDiagnosticFile(publication.url) }
        return result
    }

    func saveResult<T: Sendable>(privateFiles: [URL] = [],
                                 _ operation: @escaping @Sendable () throws -> T) async -> Result<T, Error> {
        let started = Date()
        let result = await fileWork("正在保存文件…", privateFiles: privateFiles, operation: operation)
        log += String(format: "\n文件保存耗时：%.2f 秒\n", Date().timeIntervalSince(started))
        switch result {
        case .success: title = "文件已保存"
        case .failure: title = "文件尚未保存"
        }
        return result
    }
    func recordStage(_ title: String) {
        self.title = title
        progress = nil; downloadSize = nil; componentFraction = nil; awaitingResume = false; receivedCounters = false
        diagnostic?.stage(title)
    }
    func safeDetail(_ text: String) -> String {
        TaskDiagnostic.safeDetail(text, secrets: diagnosticSecrets + (batchFailure?.secrets ?? []))
    }

    func alertDiagnostic(_ detail: String) -> AlertDiagnostic {
        alertDiagnostic(sections: [detail])
    }

    func alertDiagnostic(sections: [String]) -> AlertDiagnostic {
        let secrets = diagnosticSecrets + (batchFailure?.secrets ?? [])
        if let failure = batchFailure, diagnostic?.hasFailedResult != true {
            return failure.diagnostic.alert(sections: sections, output: failure.output.isEmpty ? failure.log : failure.output,
                                            secrets: secrets)
        }
        var record = diagnostic ?? TaskDiagnostic(title: "应用操作", tool: "UnfairPlay")
        if diagnostic == nil { record.finish("应用提示") }
        return record.alert(sections: sections, output: output.isEmpty ? log : output, secrets: secrets)
    }

    func diagnosticReport(detail: String) -> String {
        alertDiagnostic(detail).report
    }
    func stop() {
        guard !privileged && !saving else { return }
        cancelled = true; inputPrompt = nil; process?.terminate()
        sessionKeyChannel?.cancel()
    }

    private func captureBatchFailure(itemTitle: String, detail: String? = nil) {
        guard batchID != nil else { return }
        var failedDiag = diagnostic ?? TaskDiagnostic(title: itemTitle, tool: "unfairplay")
        if !failedDiag.hasFailedResult {
            failedDiag.finish("失败")
        }
        let rawOut = output.isEmpty ? (detail ?? "") : output
        let rawLog = log.isEmpty ? (rawOut.isEmpty ? "" : rawOut + "\n") : log
        let labeledOut = rawOut.isEmpty ? "[\(itemTitle)]" : "[\(itemTitle)]\n\(rawOut)"
        let labeledLog = rawLog.isEmpty ? "[\(itemTitle)]\n" : "[\(itemTitle)]\n\(rawLog)"

        if var existing = batchFailure {
            existing.diagnostic.stage("后续失败：\(itemTitle)")
            existing.output = Self.trimmedSuffix(existing.output + "\n" + labeledOut, limit: 150000)
            existing.log = Self.trimmedSuffix(existing.log + "\n" + labeledLog, limit: 30000)
            for secret in diagnosticSecrets where !existing.secrets.contains(secret) {
                existing.secrets.append(secret)
            }
            batchFailure = existing
        } else {
            batchFailure = BatchFailureSnapshot(
                diagnostic: failedDiag,
                output: rawOut,
                log: rawLog,
                secrets: diagnosticSecrets
            )
        }
    }

    private static func trimmedSuffix(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let tail = text.suffix(limit)
        if let newline = tail.firstIndex(of: "\n"), tail.index(after: newline) < tail.endIndex {
            return String(tail[tail.index(after: newline)...])
        }
        return String(tail)
    }
}
