import Foundation
import Combine
import Darwin

enum AccountDeletionPhase: String, Codable, Hashable {
    case revoking
    case cleaning
}

struct Profile: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var appleID: String?
    var requestedAppleID: String?
    var deletionPending: Bool?
    var deletionPhase: AccountDeletionPhase?
    var storeFront: String?
    var storeFrontCountry: String?
    var loginCleared: Bool?
    // No credentials or proposed identity are stored before the worker commits.
    struct PendingLogin: Codable, Hashable { let previous: Core.FileStamp? }
    var pendingLogin: PendingLogin?
    var loginUncertain: Bool?

    var isPostRevocationDeleting: Bool {
        deletionPending == true && deletionPhase != .revoking
    }

    var isDeletingInProgress: Bool {
        deletionPending == true || deletionPhase != nil
    }
}

enum ModelCheckState: Equatable {
    case checking, valid, invalid
}

@MainActor
final class Store: ObservableObject {
    @Published var profiles: [Profile] = []
    @Published var selected: UUID? {
        didSet { downloadDefaults.set(selected?.uuidString, forKey: "selectedAccountProfile"); refreshModel() }
    }
    @Published var error: String?
    @Published var storageReady = false
    @Published private(set) var downloadHistory: DownloadHistory
    @Published private(set) var downloadRecoveryNotice: String?
    private let downloadDefaults: UserDefaults
    @Published private(set) var manualIPAs: [URL] = []
    @Published private(set) var modelCheckStates: [UUID: ModelCheckState] = [:]
    @Published private(set) var modelSelectors: [UUID: Set<String>] = [:]
    @Published var modelReady = false
    @Published var modelMessage = "尚未选择账户"
    @Published var unresolvedReports = 0
    @Published private(set) var pendingArchivedReportsByAccount: [UUID: Int] = [:]
    @Published private(set) var damagedPendingReportsByAccount: [UUID: [URL]] = [:]
    @Published private(set) var unscopedLegacyJobsCount = 0
    @Published private(set) var unscopedAwaitingSaveCount = 0
    @Published private(set) var organizingReports = false
    let root: URL
    let modelTool: URL?
    private var snapshot: Data?
    private var modelCache: [UUID: (stamp: [String: Core.FileStamp]?, result: (Bool, String), selectors: Set<String>)] = [:]
    private(set) var checks: Set<UUID> = []
    private var diagnosticRunners: [UUID: Runner] = [:]
    private var versions: [UUID: Int] = [:]
    private var lockHandle: FileHandle?
    var profileURL: URL? { selected.map { root.appendingPathComponent("Models/\($0.uuidString)") } }
    var selectedProfile: Profile? { profiles.first { $0.id == selected } }
    var canUseSelected: Bool {
        storageReady && selectedProfile != nil && selectedProfile?.isDeletingInProgress != true
    }

    init(root: URL? = nil, modelTool: URL? = nil, downloadDefaults: UserDefaults = .standard) {
        self.downloadDefaults = downloadDefaults
        downloadHistory = DownloadHistory()
        // The StateObject may be realized long after the window was created.
        // Read both baselines only after the lock attempt, including read-only windows.
        defer {
            manualIPAs = readManualIPAs()
            downloadHistory = DownloadHistory(defaults: downloadDefaults)
        }
        self.root = (root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("UnfairPlayDesk")).resolvingSymlinksInPath()
        self.modelTool = modelTool ?? Bundle.main.resourceURL?.appendingPathComponent("Tools/modelcheck")
        do {
            try Core.privateDirectory(self.root)
            let lock = self.root.appendingPathComponent(".store.lock")
            let descriptor = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw DeskError("无法锁定账户数据目录。") }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); throw DeskError("已有另一个工作台正在使用这些账户，请先关闭另一个实例。") }
            lockHandle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let registry = self.root.appendingPathComponent("profiles.json")
            if try Core.fileStamp(registry) != nil {
                snapshot = try Data(contentsOf: registry)
                profiles = try JSONDecoder().decode([Profile].self, from: snapshot!)
                guard Set(profiles.map(\.id)).count == profiles.count else { throw DeskError("账户配置包含重复标识，已锁定配置写入。") }
                for profile in profiles {
                    StorefrontRegions.registerDynamic(storeFront: profile.storeFront, countryCode: profile.storeFrontCountry)
                }
            }
            storageReady = true
            if let saved = downloadDefaults.string(forKey: "selectedAccountProfile"), let id = UUID(uuidString: saved), profiles.contains(where: { $0.id == id }) { selected = id }
            else { selected = profiles.first?.id }
            try recoverInterruptedLogins()
            refreshPendingReportsCount()
            refreshUnscopedJobsCount()
            startMaintenance()
            refreshModel()
        } catch {
            storageReady = false
            self.error = "账户配置或数据目录无法安全读取，已禁止修改，避免覆盖旧资料。\n\(error.localizedDescription)"
        }
    }
    var canWriteRecords: Bool { storageReady && lockHandle != nil }
    var canEditDownloads: Bool { canWriteRecords && !downloadHistory.unreadable }

    private func readManualIPAs() -> [URL] {
        var seen = Set<URL>()
        return (downloadDefaults.stringArray(forKey: "importedIPAPaths") ?? [])
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
            .filter { seen.insert($0).inserted }
    }

    func setManualIPAs(_ files: [URL]) {
        guard files != manualIPAs else { return }
        guard canWriteRecords else { manualIPAs = files; return }
        let previous = Set(manualIPAs)
        let removed = previous.subtracting(files)
        var current = readManualIPAs().filter { !removed.contains($0) }
        var retained = Set(current)
        current += files.filter { !previous.contains($0) && retained.insert($0).inserted }
        downloadDefaults.set(current.map(\.path), forKey: "importedIPAPaths")
        manualIPAs = current
    }

    // A writer keeps the actual lock open until a detached registration has
    // completed. Its root cannot be supplied separately by the caller.
    struct JobWriter: Sendable {
        let root: URL
        private let lock: FileHandle
        fileprivate init(root: URL, lock: FileHandle) {
            self.root = root
            self.lock = lock
        }
    }
    var jobWriter: JobWriter? {
        guard canWriteRecords, let lockHandle else { return nil }
        return JobWriter(root: root, lock: lockHandle)
    }

    // The store lock guards both the profile registry and the shared history.
    // Apply changes to the latest rows, never a list captured by an older scan.
    @discardableResult
    func updateDownloads(rebuild: Bool = false, _ change: (inout [DownloadedIPA]) -> Void) -> Bool {
        guard storageReady, lockHandle != nil else { return false }
        let latest = DownloadHistory(defaults: downloadDefaults)
        guard latest.unreadable == rebuild else {
            downloadHistory = latest
            return false
        }
        var next = latest.entries
        change(&next)
        if !rebuild && next == latest.entries {
            downloadHistory = latest
            return true
        }
        do {
            let data = try JSONEncoder().encode(next)
            if latest.skipped > 0 || latest.unreadable {
                let backup = DownloadHistory.key + ".backup." + UUID().uuidString
                guard let original = downloadDefaults.object(forKey: DownloadHistory.key) else { return false }
                downloadDefaults.set(original, forKey: backup)
                guard downloadDefaults.object(forKey: backup) != nil else {
                    throw DeskError("无法备份旧下载记录，已停止写入。")
                }
            }
            downloadDefaults.set(data, forKey: DownloadHistory.key)
            downloadHistory = DownloadHistory(defaults: downloadDefaults)
            if rebuild {
                downloadRecoveryNotice = "已备份原始数据并重建下载列表。"
            } else if latest.skipped > 0 {
                // A background migration can finish before the popover opens.
                downloadRecoveryNotice = "已跳过 \(latest.skipped) 条损坏记录，原始数据已备份到本机应用偏好设置。"
            }
            return true
        } catch {
            self.error = "下载记录未能保存。\n\(error.localizedDescription)"
            return false
        }
    }

    func removeTrashedDownloads(_ removed: Set<String>, expected: [String: Core.FileStamp]) {
        guard canEditDownloads, !removed.isEmpty else { return }
        updateDownloads { rows in
            rows.removeAll { entry in
                guard removed.contains(entry.id), let moved = expected[entry.id] else { return false }
                return entry.matchesDownload(moved)
            }
        }
    }

    private func startMaintenance() {
        let directory = root, ids = Set(profiles.map(\.id))
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("Reports").path) {
            organizingReports = true
            Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .utility) {
                    Result { try Core.reviewLegacyReports(for: ids, root: directory, reportDamaged: true) }
                }.value
                guard let self else { return }
                self.organizingReports = false
                self.refreshLegacyCount()
                if case .failure(let failure) = result {
                    self.maintenanceError("旧报告归属检查未完成，未确认的报告会保留。", failure)
                }
            }
        }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("PendingReports").path) {
            let accountIDs = Array(ids)
            Task { @MainActor [weak self] in
                await Task.detached(priority: .utility) {
                    for accountID in accountIDs {
                        _ = try? Core.retryPendingReports(for: accountID, root: directory)
                    }
                }.value
                self?.refreshPendingReportsCount()
            }
        }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("Jobs").path) {
            Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .utility) {
                    Result { try WorkStage.recover(root: directory) }
                }.value
                self?.refreshUnscopedJobsCount()
                if case .failure(let failure) = result {
                    self?.maintenanceError("部分临时任务尚未清理。", failure)
                }
            }
        }
    }

    private func maintenanceError(_ message: String, _ failure: Error) {
        error = [error, message + "\n" + failure.localizedDescription].compactMap { $0 }.joined(separator: "\n\n")
    }

    private func checkedRegistry() throws -> URL {
        guard storageReady else { throw DeskError("账户配置处于只读保护状态，请先修复读取问题并重新打开软件。") }
        let path = root.appendingPathComponent("profiles.json")
        let disk = try Core.fileStamp(path) != nil ? try Data(contentsOf: path) : nil
        guard disk == snapshot else { throw DeskError("账户配置已在其他位置修改。请重新打开软件后再操作，旧配置未被覆盖。") }
        return path
    }
    func preflightWrite() throws {
        guard storageReady, lockHandle != nil else {
            throw DeskError("账户配置处于只读保护状态，请先修复读取问题并重新打开软件。")
        }
        try Core.ensureMutableNode(root, requireDirectoryWrite: true)
        let path = try checkedRegistry()
        if let stamp = try Core.fileStamp(path) {
            guard stamp.mode & S_IFMT == S_IFREG else {
                throw DeskError("账户配置文件不是普通文件，已停止修改。")
            }
            try Core.ensureMutableNode(path)
        }
        let probe = try Core.ScopedTemporaryFile(writing: Data(), in: root, prefix: ".profiles-preflight-", suffix: ".tmp")
        probe.cleanup()
    }

    func save() throws {
        let path = try checkedRegistry()
        if try Core.fileStamp(path) != nil {
            try Core.ensureMutableNode(path)
        }
        try Core.ensureMutableNode(root, requireDirectoryWrite: true)
        let data = try JSONEncoder().encode(profiles)
        let scoped = try Core.ScopedTemporaryFile(writing: data, in: root, prefix: ".profiles-", suffix: ".json")
        defer { scoped.cleanup() }
        try Core.commit(scoped.resolvedURL, to: path, expectedSource: scoped.createdStamp)
        snapshot = data
    }
    func profile(for email: String) -> Profile? {
        let key = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return profiles.first { ($0.appleID ?? $0.requestedAppleID)?.lowercased() == key }
    }
    func add(_ name: String, requestedAppleID: String? = nil) -> Profile? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard storageReady, !name.isEmpty else { return nil }
        let profile = Profile(id: UUID(), name: name, requestedAppleID: requestedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        do {
            try Core.privateDirectory(root.appendingPathComponent("Models/\(profile.id.uuidString)"))
            profiles.append(profile)
            do { try save() } catch { profiles.removeAll { $0.id == profile.id }; throw error }
            selected = profile.id; return profile
        } catch { self.error = error.localizedDescription; return nil }
    }
    private func validateIdentity(_ id: UUID, email: String) throws -> (Int, String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw DeskError("账户档案不存在。") }
        let canonical = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !canonical.isEmpty else { throw DeskError("未能读取真实 Apple 账户身份。") }
        if let expected = profiles[index].appleID {
            guard expected.lowercased() == canonical else { throw DeskError("登录账户与此档案绑定的 Apple ID 不一致，已阻止操作。请清除此账户登陆后使用 \(expected) 登录。") }
        } else {
            guard !profiles.contains(where: { $0.id != id && $0.appleID?.lowercased() == canonical }) else { throw DeskError("这个 Apple ID 已绑定其他档案，请切换到原档案使用。") }
        }
        return (index, canonical)
    }

    private func recoverInterruptedLogins() throws {
        var changed = false
        for index in profiles.indices {
            if profiles[index].pendingLogin != nil {
                discardProposal(at: index)
                changed = true
            }
            if profiles[index].deletionPhase == .revoking && profiles[index].deletionPending != true {
                // Revocation did not confirm completion before exit; keep .revoking so continuing
                // deletion re-runs idempotent revocation instead of skipping credential cleanup.
                if profiles[index].loginUncertain != true {
                    profiles[index].loginUncertain = true
                    changed = true
                }
            } else if profiles[index].deletionPending == true && profiles[index].deletionPhase == nil {
                profiles[index].deletionPhase = .cleaning
                changed = true
            }
        }
        if changed {
            try save()
        }
    }

    private func discardProposal(at index: Int) {
        guard let pending = profiles[index].pendingLogin else { return }
        if Core.sessionStamp(accountID: profiles[index].id, root: root) != pending.previous {
            // A concurrent write or a crash after the session rename is ambiguous.
            profiles[index].loginUncertain = true
        }
        profiles[index].pendingLogin = nil
    }

    func loginBinding(_ id: UUID) -> Runner.LoginBinding {
        Runner.LoginBinding(prepare: { [self] event in
            let (index, _) = try validateIdentity(id, email: event.email)
            guard !profiles[index].isDeletingInProgress, profiles[index].pendingLogin == nil else {
                throw DeskError("档案有未完成的操作，请重新打开软件核对。")
            }
            profiles[index].pendingLogin = Profile.PendingLogin(previous: Core.sessionStamp(accountID: id, root: root))
            do { try save() } catch { profiles[index].pendingLogin = nil; throw error }
        }, finish: { [self] event, committed, complete in
            guard let index = profiles.firstIndex(where: { $0.id == id }), profiles[index].pendingLogin != nil else {
                throw DeskError("找不到待确认的登录记录。")
            }
            if committed {
                try bindIdentity(id, email: event.email, storeFront: event.storeFront,
                                 storeFrontCountry: event.storeFrontCountry, needsReview: !complete)
            } else {
                let previous = profiles[index]
                discardProposal(at: index)
                do { try save() } catch { profiles[index] = previous; throw error }
            }
        })
    }

    func bindIdentity(_ id: UUID, email: String, storeFront: String? = nil, storeFrontCountry: String? = nil,
                      needsReview: Bool = false) throws {
        let (index, canonical) = try validateIdentity(id, email: email)
        let previous = profiles[index]
        profiles[index].pendingLogin = nil
        profiles[index].loginUncertain = needsReview ? true : nil
        profiles[index].appleID = canonical
        profiles[index].requestedAppleID = nil
        profiles[index].loginCleared = false
        if let storeFront {
            profiles[index].storeFront = storeFront
            if let validCountry = StorefrontRegions.validCountryCode(storeFrontCountry) {
                StorefrontRegions.registerDynamic(storeFront: storeFront, countryCode: validCountry)
                profiles[index].storeFrontCountry = validCountry
            } else {
                profiles[index].storeFrontCountry = StorefrontRegions.country(forStoreFront: storeFront)
            }
        } else if let validCountry = StorefrontRegions.validCountryCode(storeFrontCountry), let existingSF = profiles[index].storeFront {
            StorefrontRegions.registerDynamic(storeFront: existingSF, countryCode: validCountry)
            profiles[index].storeFrontCountry = validCountry
        }
        guard profiles[index] != previous else {
            _ = try checkedRegistry()
            return
        }
        do { try save() } catch { profiles[index] = previous; throw error }
    }
    @discardableResult
    func bindRefreshedSession(_ id: UUID, in output: String) throws -> Bool {
        try bindRefreshedSession(id, refresh: Core.refreshedSession(in: output))
    }
    @discardableResult
    func bindRefreshedSession(_ id: UUID, refresh: Core.SessionRefresh?) throws -> Bool {
        guard let refreshed = refresh else { return false }
        try bindIdentity(id, email: refreshed.email, storeFront: refreshed.storeFront, storeFrontCountry: refreshed.storeFrontCountry)
        return true
    }
    func markLoginCleared(_ id: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let previous = profiles[index]
        profiles[index].pendingLogin = nil
        profiles[index].loginUncertain = nil
        profiles[index].loginCleared = true
        profiles[index].storeFront = nil
        profiles[index].storeFrontCountry = nil
        do { try save() } catch { profiles[index] = previous; throw error }
    }
    func rename(_ id: UUID, to rawName: String) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw DeskError("账户档案不存在。") }
        guard !profiles[index].isDeletingInProgress else { throw DeskError("此档案删除未完成，暂不可修改名称。") }
        let nextName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nextName.isEmpty else { throw DeskError("显示名称不能为空。") }
        let previous = profiles[index]
        guard previous.name != nextName else { return }
        profiles[index].name = nextName
        do { try save() } catch { profiles[index] = previous; throw error }
    }
    func beginRevokingDeletion(_ id: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            throw DeskError("账户档案不存在。")
        }
        guard !profiles[index].isPostRevocationDeleting else { return }
        let previous = profiles[index]
        profiles[index].deletionPhase = .revoking
        do { try save() } catch { profiles[index] = previous; throw error }
    }

    func cancelRevokingDeletion(_ id: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }),
              profiles[index].deletionPhase == .revoking,
              profiles[index].deletionPending != true else { return }
        let previous = profiles[index]
        profiles[index].deletionPhase = nil
        do { try save() } catch { profiles[index] = previous; throw error }
    }

    func markDeleting(_ id: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let previous = profiles[index]
        profiles[index].deletionPending = true
        profiles[index].deletionPhase = .cleaning
        do { try save() } catch { profiles[index] = previous; throw error }
        versions[id, default: 0] += 1
        modelCache.removeValue(forKey: id)
        modelSelectors.removeValue(forKey: id)
        modelCheckStates.removeValue(forKey: id)
        diagnosticRunners[id]?.stop()
        if selected == id { modelReady = false; modelMessage = "删除尚未完成，请继续删除此档案" }
    }
    func remove(_ account: Profile) throws {
        let previous = profiles
        profiles.removeAll { $0.id == account.id }
        do { try save() } catch { profiles = previous; throw error }
        versions.removeValue(forKey: account.id)
        modelCache.removeValue(forKey: account.id)
        modelSelectors.removeValue(forKey: account.id)
        modelCheckStates.removeValue(forKey: account.id)
        if selected == account.id { selected = profiles.first?.id }
        refreshLegacyCount()
        refreshPendingReportsCount()
    }
    func pendingReportsCount(for id: UUID) -> Int {
        pendingArchivedReportsByAccount[id] ?? 0
    }
    func damagedPendingReports(for id: UUID) -> [URL] {
        damagedPendingReportsByAccount[id] ?? []
    }
    func refreshPendingReportsCount() {
        var counts: [UUID: Int] = [:]
        var damaged: [UUID: [URL]] = [:]
        for profile in profiles {
            let review = Core.reviewPendingReports(for: profile.id, root: root)
            if !review.records.isEmpty { counts[profile.id] = review.records.count }
            if !review.damaged.isEmpty { damaged[profile.id] = review.damaged }
        }
        if pendingArchivedReportsByAccount != counts {
            pendingArchivedReportsByAccount = counts
        }
        if damagedPendingReportsByAccount != damaged {
            damagedPendingReportsByAccount = damaged
        }
    }
    func refreshUnscopedJobsCount() {
        let total = (try? WorkStage.reviewUnscoped(root: root).records.count) ?? 0
        let awaiting = (try? WorkStage.awaitingSaveRecords(unscopedOnly: true, root: root).count) ?? 0
        if unscopedLegacyJobsCount != total {
            unscopedLegacyJobsCount = total
        }
        if unscopedAwaitingSaveCount != awaiting {
            unscopedAwaitingSaveCount = awaiting
        }
    }
    func refreshLegacyCount() {
        unresolvedReports = ((try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Reports"), includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }.count
    }
    func copyValidatedModels(_ source: URL, to dest: URL) throws {
        guard canUseSelected, !organizingReports else { throw DeskError("当前档案不可修改。") }
        try Core.installModels(source, to: dest)
        refreshModel(force: true)
    }
    func refreshAllModels() {
        for profile in profiles where !profile.isDeletingInProgress {
            refreshModel(accountID: profile.id)
        }
    }
    func refreshModel(accountID: UUID? = nil, force: Bool = false) {
        guard let id = accountID ?? selected, storageReady,
              profiles.contains(where: { $0.id == id && !$0.isDeletingInProgress }) else {
            if accountID == nil {
                modelReady = false
                modelMessage = selectedProfile?.isDeletingInProgress == true ? "删除尚未完成，请继续删除此档案" : "尚未选择可用账户"
            }
            return
        }
        let directory = root.appendingPathComponent("Models/\(id.uuidString)")
        if force { modelCache.removeValue(forKey: id); versions[id, default: 0] += 1 }
        let stamp = try? Core.modelStamp(directory)
        if let cached = modelCache[id], cached.stamp == stamp {
            let state: ModelCheckState = cached.result.0 ? .valid : .invalid
            if modelCheckStates[id] != state { modelCheckStates[id] = state }
            if modelSelectors[id] != cached.selectors { modelSelectors[id] = cached.selectors }
            if id == selected { modelReady = cached.result.0; modelMessage = cached.result.1 }
            return
        }
        if modelCheckStates[id] != .checking { modelCheckStates[id] = .checking }
        if modelSelectors[id] != nil { modelSelectors.removeValue(forKey: id) }
        if id == selected { modelReady = false; modelMessage = "正在校验模型…" }
        guard !checks.contains(id) else { return }
        checks.insert(id)
        let version = versions[id, default: 0]
        Task { @MainActor [weak self] in
            let preflight = await Task.detached(priority: .utility) {
                Result { try Core.modelFiles(directory) }
            }.value
            guard let self else { return }
            if case .failure(let error) = preflight {
                self.finishCheck(id, version: version, stamp: stamp, result: (false, error.localizedDescription))
                return
            }
            guard self.profiles.contains(where: { $0.id == id && !$0.isDeletingInProgress }),
                  self.versions[id, default: 0] == version else {
                self.finishCheck(id, version: version, stamp: stamp, result: (false, "模型校验已失效"))
                return
            }
            guard let tool = self.modelTool else { self.finishCheck(id, version: version, stamp: stamp, result: (false, "缺少模型校验工具")); return }
            let runner = Runner()
            runner.background = true
            self.diagnosticRunners[id] = runner
            runner.launch(tool, ["--model", directory.path], title: "校验模型") { [weak self] ok in
                let data = runner.output.data(using: .utf8) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let valid = ok && (json?["checks"] as? [String: Any])?["model_valid"] as? Bool == true
                let selectors = valid ? Set(json?["selector_ids"] as? [String] ?? []) : []
                self?.finishCheck(id, version: version, stamp: stamp,
                                  result: (valid, valid ? "模型已校验，可用于解密" : "模型校验失败，请检查格式、权限或重新初始化"), selectors: selectors)
            }
        }
    }
    private func finishCheck(_ id: UUID, version: Int, stamp: [String: Core.FileStamp]?, result: (Bool, String), selectors: Set<String> = []) {
        checks.remove(id)
        diagnosticRunners.removeValue(forKey: id)
        guard profiles.contains(where: { $0.id == id && !$0.isDeletingInProgress }) else { return }
        guard versions[id, default: 0] == version else { refreshModel(accountID: id); return }
        let directory = root.appendingPathComponent("Models/\(id.uuidString)")
        guard (try? Core.modelStamp(directory)) == stamp else { refreshModel(accountID: id); return }
        modelCache[id] = (stamp, result, selectors)
        modelCheckStates[id] = result.0 ? .valid : .invalid
        modelSelectors[id] = selectors
        if selected == id {
            modelReady = canUseSelected && result.0
            modelMessage = canUseSelected ? result.1 : "删除尚未完成，请继续删除此档案"
        }
    }
}
