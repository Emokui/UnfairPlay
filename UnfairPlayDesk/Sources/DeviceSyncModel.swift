import Foundation
import Combine
import CryptoKit
import Darwin
import Security

enum AirFairProvider: String, CaseIterable, Identifiable, Codable, Equatable {
    case i4 = "i4"
    case threeU = "3u"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .i4:
            return "i4 (a775)"
        case .threeU:
            return "3uTools (c1f2)"
        }
    }

    var shortName: String {
        switch self {
        case .i4:
            return "i4"
        case .threeU:
            return "3u"
        }
    }

    var serviceTitle: String {
        switch self {
        case .i4:
            return "i4 AirFair"
        case .threeU:
            return "3u AirFair"
        }
    }

    var profileTag: String {
        switch self {
        case .i4:
            return "a775"
        case .threeU:
            return "c1f2"
        }
    }

    var selectorID: String {
        switch self {
        case .i4:
            return IPAMetadata.a775SelectorID
        case .threeU:
            return IPAMetadata.c1f2SelectorID
        }
    }

    var primaryHost: String {
        switch self {
        case .i4:
            return "a2-s.i4.cn"
        case .threeU:
            return "a2-s.3u.com"
        }
    }

    var hostsSummary: String {
        switch self {
        case .i4:
            return "a2-s.i4.cn / a1-s.i4.cn"
        case .threeU:
            return "a2-s.3u.com / a1-s.3u.com"
        }
    }

    var counterpart: AirFairProvider {
        switch self {
        case .i4:
            return .threeU
        case .threeU:
            return .i4
        }
    }
}

enum DeviceAirFairState: Equatable {
    case syncedOnDevice
    case syncedOtherProvider(AirFairProvider)
    case unsyncedPreviouslySynced
    case unsynced
    case unknown(previouslySynced: Bool)

    var isConfirmedSynced: Bool {
        self == .syncedOnDevice
    }

    // Presentation only. The device state still belongs to the selected service.
    enum Badge: String {
        case authorized = "已授权"
        case pending = "待授权"
        case unknown = "授权状态待确认"
    }

    var badge: Badge {
        switch self {
        case .syncedOnDevice: .authorized
        case .unsynced, .unsyncedPreviouslySynced, .syncedOtherProvider: .pending
        case .unknown: .unknown
        }
    }

    func badgeHelp(for provider: AirFairProvider) -> String {
        let detail = switch self {
        case .syncedOnDevice: "设备已报告当前服务的同步标记。"
        case .syncedOtherProvider(let other): "仅检测到 \(other.displayName) 的同步标记。"
        case .unsyncedPreviouslySynced: "本机有历史同步记录，设备上未检测到当前服务的标记。"
        case .unsynced: "设备上未检测到当前服务的同步标记。"
        case .unknown(let previous): previous ? "本机有历史同步记录，当前状态无法确认。" : "暂时无法确认设备的授权状态。"
        }
        return "\(provider.displayName) · \(badge.rawValue)\n\(detail)"
    }
}

struct ConnectedIOSDevice: Decodable, Identifiable, Equatable {
    let udid: String
    let name: String
    let productType: String
    let productVersion: String
    let buildVersion: String?
    let connection: String
    let paired: Bool
    var airfairSynced: Bool
    var airfairStatus: String?
    let statusHint: String?
    var syncedSelectors: [String]? = nil
    var syncedProviders: [String]? = nil
    var stagingWarning: String? = nil

    var id: String { udid }

    enum CodingKeys: String, CodingKey {
        case udid, name, connection, paired
        case productType = "product_type"
        case productVersion = "product_version"
        case buildVersion = "build_version"
        case airfairSynced = "airfair_synced"
        case airfairStatus = "airfair_status"
        case statusHint = "status_hint"
        case syncedSelectors = "synced_selectors"
        case syncedProviders = "synced_providers"
        case stagingWarning = "staging_warning"
    }

    func resolvedAirFairState(locallyRecorded: Bool) -> DeviceAirFairState {
        if airfairSynced || airfairStatus == "synced" {
            return .syncedOnDevice
        }
        if airfairStatus == "unsynced" {
            return locallyRecorded ? .unsyncedPreviouslySynced : .unsynced
        }
        return .unknown(previouslySynced: locallyRecorded)
    }

    func resolvedAirFairState(for provider: AirFairProvider, locallyRecorded: Bool) -> DeviceAirFairState {
        let selectors = Set((syncedSelectors ?? []).map { $0.lowercased() })
        let providers = Set((syncedProviders ?? []).map { $0.lowercased() })
        if selectors.contains(provider.selectorID) || providers.contains(provider.rawValue) {
            return .syncedOnDevice
        }
        if !selectors.isEmpty || !providers.isEmpty {
            if locallyRecorded {
                return .unsyncedPreviouslySynced
            }
            let other = provider.counterpart
            if selectors.contains(other.selectorID) || providers.contains(other.rawValue) {
                return .syncedOtherProvider(other)
            }
            return .unsynced
        }
        if syncedSelectors == nil && syncedProviders == nil && (airfairSynced || airfairStatus == "synced") {
            return .syncedOnDevice
        }
        if airfairStatus == "unsynced" {
            return locallyRecorded ? .unsyncedPreviouslySynced : .unsynced
        }
        return .unknown(previouslySynced: locallyRecorded)
    }

    var systemSummary: String {
        let parts = [
            productType.isEmpty ? nil : productType,
            productVersion.isEmpty ? nil : "iOS \(productVersion)",
            connection.isEmpty ? nil : connection
        ].compactMap { $0 }
        return parts.joined(separator: " · ")
    }
}

struct DeviceSelectionTracker: Equatable {
    private(set) var selectedUDID: String?
    private(set) var pinnedUDID: String?
    private(set) var pinnedName: String?
    private(set) var disconnectedDeviceName: String?

    static func canonicalUDID(_ udid: String) -> String {
        udid.replacingOccurrences(of: "-", with: "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    mutating func select(_ udid: String, in devices: [ConnectedIOSDevice]) {
        let key = Self.canonicalUDID(udid)
        guard !key.isEmpty else { return }
        if let match = devices.first(where: { Self.canonicalUDID($0.udid) == key }) {
            selectedUDID = match.udid
            pinnedUDID = key
            pinnedName = match.name
            disconnectedDeviceName = nil
        } else {
            selectedUDID = nil
            pinnedUDID = key
        }
    }

    mutating func applyRefresh(_ devices: [ConnectedIOSDevice]) {
        if let pinned = pinnedUDID {
            if let match = devices.first(where: { Self.canonicalUDID($0.udid) == pinned }) {
                selectedUDID = match.udid
                pinnedName = match.name
                disconnectedDeviceName = nil
            } else {
                selectedUDID = nil
                disconnectedDeviceName = pinnedName ?? "原选设备"
            }
            return
        }
        if let initial = devices.first(where: { $0.connection.contains("USB") }) ?? devices.first {
            selectedUDID = initial.udid
            pinnedUDID = Self.canonicalUDID(initial.udid)
            pinnedName = initial.name
            disconnectedDeviceName = nil
        } else {
            selectedUDID = nil
            disconnectedDeviceName = nil
        }
    }

    mutating func clearOnError() {
        selectedUDID = nil
    }

    func activeDevice(in devices: [ConnectedIOSDevice]) -> ConnectedIOSDevice? {
        guard let selectedUDID else { return nil }
        let key = Self.canonicalUDID(selectedUDID)
        return devices.first { Self.canonicalUDID($0.udid) == key }
    }
}

enum DeviceMonitorSignal: Equatable, Sendable {
    case changed
    case degraded
    case recovered
}

struct DevicePrivacyStore: Sendable {
    static let keyByteCount = 32
    static let tokenPrefix = "hmac-v1:"
    static let stagingMetaKeyIDField = "_meta:key-id-v1"
    static let stagingKeyIDPrefix = "hmac-key-v1:"
    private static let processLock = NSLock()
    let baseDirectory: URL
    let keyFile: URL
    let lockFile: URL

    enum LockAttempt<T> {
        case acquired(T)
        case contended
        case unavailable(Error)
    }

    init(root: URL? = nil) {
        let base = (root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UnfairPlayDesk")).resolvingSymlinksInPath()
        self.baseDirectory = base
        self.keyFile = base.appendingPathComponent("device-privacy-v1.key")
        self.lockFile = base.appendingPathComponent(".device-privacy.lock")
    }

    func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        let dir = lockFile.deletingLastPathComponent()
        try Core.privateDirectory(dir)
        let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw DeskError("无法打开本机设备历史记录互斥锁。")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw DeskError("本机设备历史记录互斥锁文件异常。")
        }
        guard flock(fd, LOCK_EX) == 0 else {
            throw DeskError("无法锁定本机设备历史记录。")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    func tryNonBlockingLock<T>(_ body: () throws -> T) -> LockAttempt<T> {
        guard Self.processLock.try() else {
            return .contended
        }
        defer { Self.processLock.unlock() }
        let dir = lockFile.deletingLastPathComponent()
        do {
            try Core.privateDirectory(dir)
        } catch {
            return .unavailable(error)
        }
        let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            return .unavailable(DeskError("无法打开本机设备历史记录互斥锁。"))
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return .unavailable(DeskError("本机设备历史记录互斥锁文件异常。"))
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                return .contended
            }
            return .unavailable(DeskError("无法锁定本机设备历史记录。"))
        }
        defer { _ = flock(fd, LOCK_UN) }
        do {
            return .acquired(try body())
        } catch {
            return .unavailable(error)
        }
    }

    private func readExistingKey() throws -> Data? {
        let fd = Darwin.open(keyFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              Int(info.st_size) == Self.keyByteCount else {
            throw DeskError("本机设备标识密钥文件无效，已停止覆盖。")
        }
        var buffer = Data(count: Self.keyByteCount)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < Self.keyByteCount {
                let n = Darwin.read(fd, base.advanced(by: offset), Self.keyByteCount - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        guard ok else {
            throw DeskError("无法读取本机设备标识密钥文件。")
        }
        return buffer
    }

    func loadOrCreateKey() throws -> Data {
        if let existing = try readExistingKey() {
            return existing
        }
        let dir = keyFile.deletingLastPathComponent()
        try Core.privateDirectory(dir)
        var secret = Data(count: Self.keyByteCount)
        let randomStatus = secret.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, Self.keyByteCount, base)
        }
        guard randomStatus == errSecSuccess else {
            throw DeskError("无法生成本机设备标识密钥。")
        }
        let temp = try Core.writePrivateTemporaryFile(secret, in: dir, prefix: ".device-privacy-key-", suffix: ".tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        let renamed = temp.path.withCString { from in
            keyFile.path.withCString { to in
                renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        if renamed == 0 {
            return secret
        }
        if errno == EEXIST, let concurrent = try readExistingKey() {
            return concurrent
        }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    func token(forUDID udid: String) throws -> String? {
        let canonical = DeviceSelectionTracker.canonicalUDID(udid)
        guard !canonical.isEmpty else { return nil }
        let secret = try loadOrCreateKey()
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(("device-sync-pref-v1:" + canonical).utf8),
            using: SymmetricKey(data: secret)
        )
        return Self.tokenPrefix + mac.map { String(format: "%02x", $0) }.joined()
    }

    func readOnlyToken(forUDID udid: String) -> String? {
        let canonical = DeviceSelectionTracker.canonicalUDID(udid)
        guard !canonical.isEmpty,
              let secret = try? readExistingKey() else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(("device-sync-pref-v1:" + canonical).utf8),
            using: SymmetricKey(data: secret)
        )
        return Self.tokenPrefix + mac.map { String(format: "%02x", $0) }.joined()
    }

    func inspectLocalStagingWarning() -> String? {
        let journal = baseDirectory.appendingPathComponent("pending-device-staging.json")
        var jStat = stat()
        guard lstat(journal.path, &jStat) == 0 else {
            if errno == ENOENT { return nil }
            return "无法读取设备暂存记录 pending-device-staging.json，请检查应用数据目录权限。"
        }
        guard jStat.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: journal),
              let entries = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return "设备暂存记录 pending-device-staging.json 无效或已损坏，请核对应用数据目录。"
        }
        let deviceKeys = entries.keys.filter { !$0.hasPrefix("_meta:") }
        guard !deviceKeys.isEmpty else { return nil }
        let hasDerived = deviceKeys.contains { $0.hasPrefix(Self.tokenPrefix) }
        guard hasDerived || entries[Self.stagingMetaKeyIDField] != nil else { return nil }

        let companionKey = baseDirectory.appendingPathComponent("pending-device-staging.json.key")
        let kfd = Darwin.open(companionKey.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if kfd < 0 {
            if errno == ENOENT {
                return "检测到已有加密设备暂存记录但缺少配套密钥 pending-device-staging.json.key，已保留原记录；请恢复原配套密钥文件。"
            }
            return "无法读取设备暂存配套密钥 pending-device-staging.json.key，请检查权限。"
        }
        defer { Darwin.close(kfd) }
        var kStat = stat()
        guard Darwin.fstat(kfd, &kStat) == 0,
              kStat.st_mode & S_IFMT == S_IFREG,
              Int(kStat.st_size) == Self.keyByteCount else {
            return "设备暂存配套密钥 pending-device-staging.json.key 无效，请检查应用数据目录。"
        }
        var secret = Data(count: Self.keyByteCount)
        let readOK = secret.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < Self.keyByteCount {
                let n = Darwin.read(kfd, base.advanced(by: offset), Self.keyByteCount - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        guard readOK else {
            return "无法读取设备暂存配套密钥 pending-device-staging.json.key。"
        }
        if let recordedMeta = entries[Self.stagingMetaKeyIDField] {
            let mac = HMAC<SHA256>.authenticationCode(
                for: Data("device-staging-key-id-v1".utf8),
                using: SymmetricKey(data: secret)
            )
            let expectedTag = Self.stagingKeyIDPrefix + mac.map { String(format: "%02x", $0) }.joined()
            if recordedMeta.count != 1 || recordedMeta[0] != expectedTag {
                return "检测到 pending-device-staging.json 与配套密钥 .key 不匹配（可能来自不同备份），已保留原记录；请恢复原配套密钥文件。"
            }
        }
        return nil
    }
}

@MainActor
final class DeviceScanner: ObservableObject {
    static func tokenDefaultsKey(for provider: AirFairProvider) -> String {
        switch provider {
        case .threeU:
            return "airfairSyncedDeviceTokens_v1_3u"
        case .i4:
            return "airfairSyncedDeviceTokens_v1_i4"
        }
    }

    static func legacySyncedDefaultsKey(for provider: AirFairProvider) -> String {
        switch provider {
        case .threeU:
            return "airfairSyncedDeviceUDIDs"
        case .i4:
            return "airfairSyncedDeviceUDIDs_i4"
        }
    }

    @Published private(set) var devices: [ConnectedIOSDevice] = []
    @Published private(set) var selectionTracker = DeviceSelectionTracker()
    @Published private(set) var locallyRecordedTokensByProvider: [AirFairProvider: Set<String>] = [:]
    private var unmigratedLegacyUDIDsByProvider: [AirFairProvider: Set<String>] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var syncHistoryLockError: String?
    @Published private(set) var stagingRecoveryWarning: String?
    @Published private(set) var hasScanned = false
    typealias Fetch = @MainActor () async -> Result<[ConnectedIOSDevice], Error>
    private let defaults: UserDefaults
    private let privacyStore: DevicePrivacyStore
    private let fetch: Fetch
    private let usesDefaultDeviceFetch: Bool
    private var refreshQueued = false
    private var pendingContendedMutations: [SyncedRecordMutation] = []
    private var contentionRetryTask: Task<Void, Never>?
    private var usbChanges: AnyCancellable?
    private var monitorStatusSubscription: AnyCancellable?
    @Published private(set) var usbMonitoringUnavailable = false
    @Published private(set) var muxMonitoringDegraded = false

    init(root: URL? = nil, defaults: UserDefaults = .standard, fetch: Fetch? = nil) {
        self.defaults = defaults
        let store = DevicePrivacyStore(root: root)
        self.privacyStore = store
        self.usesDefaultDeviceFetch = (fetch == nil)
        self.fetch = fetch ?? { await DeviceScanner.fetchDevices() }
        self.stagingRecoveryWarning = store.inspectLocalStagingWarning()
        _ = applySyncedRecordMutation(.migrateOnly)
    }

    var hasAnyLocalSyncRecords: Bool {
        for provider in AirFairProvider.allCases {
            if !(defaults.stringArray(forKey: Self.tokenDefaultsKey(for: provider)) ?? []).isEmpty {
                return true
            }
            if !(defaults.stringArray(forKey: Self.legacySyncedDefaultsKey(for: provider)) ?? []).isEmpty {
                return true
            }
        }
        return unmigratedLegacyUDIDsByProvider.values.contains(where: { !$0.isEmpty })
    }

    private static func isDerivedToken(_ value: String) -> Bool {
        guard value.hasPrefix(DevicePrivacyStore.tokenPrefix) else { return false }
        let hex = value.dropFirst(DevicePrivacyStore.tokenPrefix.count)
        return hex.count == 64 && hex.allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }

    private enum SyncedRecordMutation: Equatable {
        case migrateOnly
        case insert(provider: AirFairProvider, canonicalUDID: String)
        case clearAll
    }

    private static func readOnlySyncedRecords(
        defaults: UserDefaults
    ) -> (tokens: [AirFairProvider: Set<String>], unmigratedLegacy: [AirFairProvider: Set<String>]) {
        var tokensByProvider: [AirFairProvider: Set<String>] = [:]
        var unmigratedByProvider: [AirFairProvider: Set<String>] = [:]
        for provider in AirFairProvider.allCases {
            let tokenKey = tokenDefaultsKey(for: provider)
            let legacyKey = legacySyncedDefaultsKey(for: provider)
            let rawStored = defaults.stringArray(forKey: tokenKey) ?? []
            let tokens = Set(rawStored.filter(isDerivedToken))
            var rawUDIDs = Set(rawStored.filter { !isDerivedToken($0) }.map(DeviceSelectionTracker.canonicalUDID).filter { !$0.isEmpty })
            if let legacyList = defaults.stringArray(forKey: legacyKey) {
                for item in legacyList {
                    let canonical = DeviceSelectionTracker.canonicalUDID(item)
                    if !canonical.isEmpty { rawUDIDs.insert(canonical) }
                }
            }
            tokensByProvider[provider] = tokens
            if !rawUDIDs.isEmpty {
                unmigratedByProvider[provider] = rawUDIDs
            }
        }
        return (tokensByProvider, unmigratedByProvider)
    }

    // Must ONLY run while holding DevicePrivacyStore's .device-privacy.lock.
    private static func executeLockedTransaction(
        defaults: UserDefaults,
        privacyStore: DevicePrivacyStore,
        mutation: SyncedRecordMutation
    ) -> (tokens: [AirFairProvider: Set<String>], unmigratedLegacy: [AirFairProvider: Set<String>]) {
        if case .clearAll = mutation {
            for provider in AirFairProvider.allCases {
                defaults.removeObject(forKey: tokenDefaultsKey(for: provider))
                defaults.removeObject(forKey: legacySyncedDefaultsKey(for: provider))
            }
            return ([:], [:])
        }

        var tokensByProvider: [AirFairProvider: Set<String>] = [:]
        var unmigratedByProvider: [AirFairProvider: Set<String>] = [:]

        for provider in AirFairProvider.allCases {
            let tokenKey = tokenDefaultsKey(for: provider)
            let legacyKey = legacySyncedDefaultsKey(for: provider)
            let rawStored = defaults.stringArray(forKey: tokenKey) ?? []
            var tokens = Set(rawStored.filter(isDerivedToken))
            var rawUDIDs = Set(rawStored.filter { !isDerivedToken($0) }.map(DeviceSelectionTracker.canonicalUDID).filter { !$0.isEmpty })
            let hasLegacyKey = defaults.object(forKey: legacyKey) != nil
            if let legacyList = defaults.stringArray(forKey: legacyKey) {
                for item in legacyList {
                    let canonical = DeviceSelectionTracker.canonicalUDID(item)
                    if !canonical.isEmpty { rawUDIDs.insert(canonical) }
                }
            }
            var needsWrite = !rawUDIDs.isEmpty || hasLegacyKey || rawStored.count != tokens.count
            if case .insert(let targetProvider, let insertedUDID) = mutation,
               targetProvider == provider, !insertedUDID.isEmpty {
                rawUDIDs.insert(insertedUDID)
                needsWrite = true
            }

            if needsWrite {
                do {
                    for udid in rawUDIDs {
                        if let derived = try privacyStore.token(forUDID: udid) {
                            tokens.insert(derived)
                        }
                    }
                    let sortedTokens = Array(tokens).sorted()
                    if sortedTokens != rawStored {
                        defaults.set(sortedTokens, forKey: tokenKey)
                    }
                    let persisted = Set(defaults.stringArray(forKey: tokenKey) ?? [])
                    if tokens.isSubset(of: persisted) && persisted.allSatisfy(isDerivedToken) {
                        tokens = persisted
                        if hasLegacyKey {
                            defaults.removeObject(forKey: legacyKey)
                        }
                    } else {
                        unmigratedByProvider[provider] = rawUDIDs
                    }
                } catch {
                    unmigratedByProvider[provider] = rawUDIDs
                }
            }
            tokensByProvider[provider] = tokens
        }
        return (tokensByProvider, unmigratedByProvider)
    }

    private func enqueueContendedMutation(_ mutation: SyncedRecordMutation, timeout: TimeInterval = 1.5) {
        if case .clearAll = mutation {
            pendingContendedMutations = [.clearAll]
        } else if mutation == .migrateOnly {
            if pendingContendedMutations.isEmpty {
                pendingContendedMutations.append(.migrateOnly)
            }
        } else if !pendingContendedMutations.contains(mutation) {
            pendingContendedMutations.append(mutation)
        }
        guard contentionRetryTask == nil else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.05, timeout)
        contentionRetryTask = Task { @MainActor [weak self] in
            defer { self?.contentionRetryTask = nil }
            while let self, !self.pendingContendedMutations.isEmpty {
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    self.pendingContendedMutations.removeAll()
                    self.syncHistoryLockError = "等待本机设备历史记录互斥锁超时，暂未写入更改，请稍后重试。"
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
                if Task.isCancelled { return }
                let queued = self.pendingContendedMutations
                let attempt = self.privacyStore.tryNonBlockingLock {
                    var latest: (tokens: [AirFairProvider: Set<String>], unmigratedLegacy: [AirFairProvider: Set<String>]) = ([:], [:])
                    for step in queued {
                        latest = Self.executeLockedTransaction(defaults: self.defaults, privacyStore: self.privacyStore, mutation: step)
                    }
                    return latest
                }
                switch attempt {
                case .acquired(let committed):
                    self.pendingContendedMutations.removeFirst(min(queued.count, self.pendingContendedMutations.count))
                    if self.locallyRecordedTokensByProvider != committed.tokens {
                        self.locallyRecordedTokensByProvider = committed.tokens
                    }
                    self.unmigratedLegacyUDIDsByProvider = committed.unmigratedLegacy
                    if self.syncHistoryLockError != nil {
                        self.syncHistoryLockError = nil
                    }
                case .unavailable(let err):
                    self.pendingContendedMutations.removeAll()
                    self.syncHistoryLockError = err.localizedDescription
                    return
                case .contended:
                    continue
                }
            }
        }
    }

    @discardableResult
    private func applySyncedRecordMutation(_ mutation: SyncedRecordMutation, queueOnContention: Bool = true) -> Bool {
        let attempt = privacyStore.tryNonBlockingLock {
            if !pendingContendedMutations.isEmpty {
                for step in pendingContendedMutations {
                    _ = Self.executeLockedTransaction(defaults: defaults, privacyStore: privacyStore, mutation: step)
                }
                pendingContendedMutations.removeAll()
            }
            return Self.executeLockedTransaction(defaults: defaults, privacyStore: privacyStore, mutation: mutation)
        }
        switch attempt {
        case .acquired(let committed):
            contentionRetryTask?.cancel()
            contentionRetryTask = nil
            if locallyRecordedTokensByProvider != committed.tokens {
                locallyRecordedTokensByProvider = committed.tokens
            }
            unmigratedLegacyUDIDsByProvider = committed.unmigratedLegacy
            if syncHistoryLockError != nil {
                syncHistoryLockError = nil
            }
            return true
        case .unavailable(let error):
            // Never fall back to unlocked writes; remain strictly read-only and surface the lock error.
            let snapshot = Self.readOnlySyncedRecords(defaults: defaults)
            if locallyRecordedTokensByProvider != snapshot.tokens {
                locallyRecordedTokensByProvider = snapshot.tokens
            }
            unmigratedLegacyUDIDsByProvider = snapshot.unmigratedLegacy
            syncHistoryLockError = error.localizedDescription
            return false
        case .contended:
            let snapshot = Self.readOnlySyncedRecords(defaults: defaults)
            if locallyRecordedTokensByProvider != snapshot.tokens {
                locallyRecordedTokensByProvider = snapshot.tokens
            }
            unmigratedLegacyUDIDsByProvider = snapshot.unmigratedLegacy
            if queueOnContention {
                enqueueContendedMutation(mutation)
            } else {
                syncHistoryLockError = "本机设备历史记录正被另一进程占用，暂未修改记录，请稍后重试。"
            }
            return false
        }
    }

    func reloadSyncedRecords() {
        _ = applySyncedRecordMutation(.migrateOnly, queueOnContention: true)
    }

    func markSynced(_ udid: String, provider: AirFairProvider = .i4) {
        let canonical = DeviceSelectionTracker.canonicalUDID(udid)
        guard !canonical.isEmpty else { return }
        _ = applySyncedRecordMutation(.insert(provider: provider, canonicalUDID: canonical), queueOnContention: true)

        for index in devices.indices where DeviceSelectionTracker.canonicalUDID(devices[index].udid) == canonical {
            devices[index].airfairSynced = true
            devices[index].airfairStatus = "synced"
            var selectors = devices[index].syncedSelectors ?? []
            if !selectors.contains(where: { $0.caseInsensitiveCompare(provider.selectorID) == .orderedSame }) {
                selectors.append(provider.selectorID)
            }
            devices[index].syncedSelectors = selectors
            var providers = devices[index].syncedProviders ?? []
            if !providers.contains(where: { $0.caseInsensitiveCompare(provider.rawValue) == .orderedSame }) {
                providers.append(provider.rawValue)
            }
            devices[index].syncedProviders = providers
        }
    }

    @discardableResult
    func clearLocalSyncRecords() -> Bool {
        applySyncedRecordMutation(.clearAll, queueOnContention: false)
    }

    func clearLocalSyncRecordsAsync(timeout: TimeInterval = 1.5) async -> Bool {
        if applySyncedRecordMutation(.clearAll, queueOnContention: false) {
            return true
        }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.05, timeout)
        while ProcessInfo.processInfo.systemUptime < deadline {
            // Stop immediately if the lock file itself is invalid/inaccessible rather than contended.
            switch privacyStore.tryNonBlockingLock({ () }) {
            case .unavailable(let err):
                syncHistoryLockError = err.localizedDescription
                return false
            case .acquired, .contended:
                break
            }
            if applySyncedRecordMutation(.clearAll, queueOnContention: false) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        syncHistoryLockError = "等待本机设备历史记录互斥锁超时，未执行清除，请稍后重试。"
        return false
    }

    func airFairState(for device: ConnectedIOSDevice, provider: AirFairProvider) -> DeviceAirFairState {
        let canonical = DeviceSelectionTracker.canonicalUDID(device.udid)
        let persistedTokens = Set((defaults.stringArray(forKey: Self.tokenDefaultsKey(for: provider)) ?? []).filter(Self.isDerivedToken))
        let persistedLegacy = Set((defaults.stringArray(forKey: Self.legacySyncedDefaultsKey(for: provider)) ?? [])
            .map(DeviceSelectionTracker.canonicalUDID))
        let recordedByToken: Bool
        let derivedToken: String? = syncHistoryLockError == nil
            ? (try? privacyStore.token(forUDID: canonical))
            : privacyStore.readOnlyToken(forUDID: canonical)
        if let token = derivedToken {
            recordedByToken = persistedTokens.contains(token)
        } else {
            recordedByToken = false
        }
        let recorded = recordedByToken
            || persistedLegacy.contains(canonical)
            || (unmigratedLegacyUDIDsByProvider[provider]?.contains(canonical) == true
                && defaults.object(forKey: Self.tokenDefaultsKey(for: provider)) == nil
                && defaults.object(forKey: Self.legacySyncedDefaultsKey(for: provider)) == nil)
        return device.resolvedAirFairState(for: provider, locallyRecorded: recorded)
    }

    func selectDevice(_ udid: String) {
        selectionTracker.select(udid, in: devices)
    }

    var selectedDevice: ConnectedIOSDevice? {
        selectionTracker.activeDevice(in: devices)
    }

    var disconnectedDeviceName: String? {
        selectionTracker.disconnectedDeviceName
    }

    var hasIncompleteDeviceState: Bool {
        devices.contains { !$0.paired || $0.airfairStatus == nil || $0.airfairStatus == "unknown" }
    }

    // Re-check only when a prior scan failed, monitoring is unavailable/degraded, or a connected
    // device is still awaiting screen unlock / "Trust This Computer" / AFC readiness.
    func refreshIfNeededOnFocus() {
        guard hasScanned else { return }
        if usbMonitoringUnavailable || muxMonitoringDegraded || errorMessage != nil || hasIncompleteDeviceState {
            refresh(afterChange: true)
        }
    }

    // The window owns the scanner, so changing pages does not restart the listener.
    func startMonitoring(_ events: AnyPublisher<Void, Never>?) {
        startMonitoringSignals(events?.map { DeviceMonitorSignal.changed }.eraseToAnyPublisher())
    }

    func startMonitoringSignals(_ signals: AnyPublisher<DeviceMonitorSignal, Never>?) {
        guard usbChanges == nil, !usbMonitoringUnavailable else { return }
        if let signals {
            monitorStatusSubscription = signals
                .receive(on: DispatchQueue.main)
                .sink { [weak self] signal in
                    guard let self else { return }
                    switch signal {
                    case .degraded:
                        if !self.muxMonitoringDegraded { self.muxMonitoringDegraded = true }
                    case .recovered:
                        if self.muxMonitoringDegraded { self.muxMonitoringDegraded = false }
                    case .changed:
                        break
                    }
                }
            // A single plug can publish several USB notifications before the device is ready.
            usbChanges = signals
                .filter { $0 == .changed }
                .map { _ in () }
                .debounce(for: .milliseconds(650), scheduler: DispatchQueue.main)
                .sink { [weak self] in self?.refresh(afterChange: true) }
        } else {
            usbMonitoringUnavailable = true
        }
        if !hasScanned { refresh() }
    }

    func refresh(afterChange: Bool = false) {
        guard !refreshing else {
            if afterChange { refreshQueued = true }
            return
        }
        refreshing = true
        Task {
            var outcome = await fetch()
            while refreshQueued {
                refreshQueued = false
                outcome = await fetch()
            }
            refreshing = false
            if !hasScanned { hasScanned = true }
            switch outcome {
            case .success(let list):
                if errorMessage != nil { errorMessage = nil }
                reloadSyncedRecords()
                let cliWarning = list.compactMap(\.stagingWarning).first { !$0.isEmpty }
                let localWarning = privacyStore.inspectLocalStagingWarning()
                let nextWarning = cliWarning ?? localWarning
                if stagingRecoveryWarning != nextWarning {
                    stagingRecoveryWarning = nextWarning
                }
                if devices != list { devices = list }
                var nextTracker = selectionTracker
                nextTracker.applyRefresh(list)
                if selectionTracker != nextTracker { selectionTracker = nextTracker }
            case .failure(let error):
                if !devices.isEmpty { devices = [] }
                var nextTracker = selectionTracker
                nextTracker.clearOnError()
                if selectionTracker != nextTracker { selectionTracker = nextTracker }
                let message = error.localizedDescription
                if errorMessage != message { errorMessage = message }
            }
        }
    }

    private static func fetchDevices() async -> Result<[ConnectedIOSDevice], Error> {
        do {
            try await Core.bundleVerification.value
        } catch {
            return .failure(error)
        }
        guard let tools = Bundle.main.resourceURL?.appendingPathComponent("Tools") else {
            return .failure(DeskError("找不到内置工具目录。"))
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = tools.appendingPathComponent("worker")
            process.arguments = ["--parent", String(pid), tools.appendingPathComponent("ios-sync").path, "list"]
            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return .failure(error)
            }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return DeviceListResponse.parse(data, status: process.terminationStatus)
        }.value
    }
}

struct DeviceListResponse: Decodable {
    static func parse(_ data: Data, status: Int32) -> Result<[ConnectedIOSDevice], Error> {
        let decoded = try? JSONDecoder().decode(Self.self, from: data)
        if let decoded, !decoded.success, let message = decoded.error, !message.isEmpty {
            return .failure(DeskError(message))
        }
        guard status == 0 else {
            return .failure(DeskError("读取已连接 iOS 设备失败（退出码 \(status)）。"))
        }
        guard let decoded, decoded.success, let devices = decoded.devices else {
            return .failure(DeskError("设备列表响应不完整或格式无效，请刷新后重试。"))
        }
        if let topWarning = decoded.stagingWarning, !topWarning.isEmpty, !devices.isEmpty {
            var annotated = devices
            if annotated[0].stagingWarning == nil {
                annotated[0].stagingWarning = topWarning
            }
            return .success(annotated)
        }
        return .success(devices)
    }

    let success: Bool
    let devices: [ConnectedIOSDevice]?
    let error: String?
    let stagingWarning: String?

    enum CodingKeys: String, CodingKey {
        case success, devices, error
        case stagingWarning = "staging_warning"
    }
}

struct DeviceIPASelection: Equatable {
    var url: URL
    var stamp: Core.FileStamp
}

enum C1F2ModelResolution: Equatable {
    case alreadyTarget(AirFairProvider)
    case builtinCrossConvert(from: AirFairProvider, to: AirFairProvider)
    case model(directory: URL, accountID: UUID, profileName: String)
    case clearNotSupported
    case missingModel(String)

    private static let missingReason = "尚未找到与此 IPA 许可匹配的账户模型，请先在「账户与模型」导入或初始化对应模型。"

    static func resolve(
        metadata: IPAMetadata?,
        target provider: AirFairProvider,
        root: URL,
        profiles: [Profile],
        selected: UUID?,
        selectors: [UUID: Set<String>],
        states: [UUID: ModelCheckState],
        selectedModelReady: Bool
    ) -> C1F2ModelResolution {
        if let metadata {
            if metadata.status == .clear {
                return .clearNotSupported
            }
            if metadata.isA775Personalized {
                return provider == .i4 ? .alreadyTarget(.i4) : .builtinCrossConvert(from: .i4, to: provider)
            }
            if metadata.isC1F2Personalized {
                return provider == .threeU ? .alreadyTarget(.threeU) : .builtinCrossConvert(from: .threeU, to: provider)
            }
            if metadata.selectorScanComplete == true,
               let ids = metadata.selectorIDs, !ids.isEmpty {
                let required = Set(ids)
                let valid = profiles.filter { !$0.isDeletingInProgress && states[$0.id] == .valid }
                let matched = valid.filter { required.isSubset(of: selectors[$0.id] ?? []) }
                if let chosen = matched.first(where: { $0.id == selected }) ?? matched.first {
                    let dir = root.appendingPathComponent("Models/\(chosen.id.uuidString)")
                    return .model(directory: dir, accountID: chosen.id, profileName: chosen.name)
                }
                let unindexed = valid.filter { (selectors[$0.id] ?? []).isEmpty }
                if let chosen = unindexed.first(where: { $0.id == selected }) ?? unindexed.first {
                    let dir = root.appendingPathComponent("Models/\(chosen.id.uuidString)")
                    return .model(directory: dir, accountID: chosen.id, profileName: chosen.name)
                }
                return .missingModel(missingReason)
            }
        }
        if selectedModelReady,
           let id = selected,
           let profile = profiles.first(where: { $0.id == id && !$0.isDeletingInProgress }) {
            let dir = root.appendingPathComponent("Models/\(id.uuidString)")
            return .model(directory: dir, accountID: id, profileName: profile.name)
        }
        return .missingModel(missingReason)
    }
}

enum C1F2Naming {
    private static func strippedPermasignStem(_ input: URL) -> String {
        let stem = input.deletingPathExtension().lastPathComponent
        let lower = stem.lowercased()
        for suffix in [".c1f2", ".a775"] where lower.hasSuffix(suffix) {
            return String(stem.dropLast(suffix.count))
        }
        return stem
    }

    static func suggestedFilename(for input: URL, profileTag: String = "c1f2") -> String {
        let stem = strippedPermasignStem(input)
        return "\(stem).\(profileTag).ipa"
    }

    static func unusedTarget(for input: URL, in folder: URL, profileTag: String = "c1f2",
                             pinnedParent: Core.DirectoryStamp? = nil) throws -> Core.OutputTarget {
        let stem = strippedPermasignStem(input)
        var index = 1
        while true {
            let suffix = index == 1 ? "" : "-\(index)"
            let target = try Core.OutputTarget(folder.appendingPathComponent("\(stem)\(suffix).\(profileTag).ipa"),
                                               pinnedParent: pinnedParent)
            if target.original == nil { return target }
            index += 1
        }
    }
}
