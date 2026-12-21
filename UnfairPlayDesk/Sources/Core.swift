import Foundation
import CryptoKit
import Darwin
import Security

struct DeskError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum Core {
    // Share one background check across foreground tools and model diagnostics.
    static let bundleVerification = Task.detached(priority: .userInitiated) { try verifyBundle() }
    struct FileStamp: Equatable, Codable {
        let device: dev_t, inode: ino_t, size: off_t, mode: mode_t
        let modifiedSeconds: Int, modifiedNanos: Int, changedSeconds: Int, changedNanos: Int
        var generation: Data? = nil

        func matchesIPA(_ current: FileStamp?) -> Bool {
            guard let current, matchesRegularFile(current) else { return false }
            if let generation, let next = current.generation { return generation == next }
            // No version information on this volume. Require a strict stamp.
            return changedSeconds == current.changedSeconds && changedNanos == current.changedNanos
        }

        // ctime includes Finder metadata changes, even if no data was written.
        func matchesRegularFile(_ other: FileStamp) -> Bool {
            device == other.device && inode == other.inode && mode == other.mode
                && mode & S_IFMT == S_IFREG && size == other.size
                && modifiedSeconds == other.modifiedSeconds && modifiedNanos == other.modifiedNanos
        }
    }
    private static func rawStamp(_ url: URL) throws -> FileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileStamp(device: info.st_dev, inode: info.st_ino, size: info.st_size, mode: info.st_mode,
                         modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
                         changedSeconds: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec)
    }
    static func fileStamp(_ url: URL) throws -> FileStamp? {
        guard var stamp = try rawStamp(url) else { return nil }
        guard stamp.mode & S_IFMT == S_IFREG, url.pathExtension.lowercased() == "ipa" else { return stamp }
        // Don't combine an earlier inode with a later file's generation.
        for _ in 0..<2 {
            guard let generation = contentGeneration(url) else { return stamp }
            guard let latest = try rawStamp(url) else { return nil }
            if latest == stamp {
                stamp.generation = generation
                return stamp
            }
            stamp = latest
            if stamp.mode & S_IFMT != S_IFREG { break }
        }
        return stamp
    }

    static func isMissingFile(_ url: URL) -> Bool {
        var info = stat()
        if fstatat(AT_FDCWD, url.path, &info, 0) == 0 {
            return info.st_mode & S_IFMT != S_IFREG
        }
        // Keep references when macOS denies access instead of reporting a missing file.
        return errno == ENOENT || errno == ENOTDIR
    }
    // Only use a generation read from a fresh URL. URL resource values can
    // otherwise be cached across a write. Unsupported volumes stay strict.
    private static func contentGeneration(_ file: URL) -> Data? {
        let fresh = URL(fileURLWithPath: file.path, isDirectory: false)
        guard let values = try? fresh.resourceValues(forKeys: [.generationIdentifierKey]),
              let generation = values.generationIdentifier as? Data, !generation.isEmpty else { return nil }
        return generation
    }

    static func recycleIPAs(_ files: [URL], expected: [String: FileStamp],
                            move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
        -> (removed: Set<String>, failures: [String]) {
        var removed = Set<String>()
        var failures: [String] = []
        var seen = Set<String>()
        for file in files {
            let path = file.standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            let fact = IPAFileFact.read(file)
            if let issue = fact.issue(expected: expected[path]) {
                // Only allow metadata drift in a batch if both versions are known.
                guard files.count > 1, let original = expected[path], original.generation != nil,
                      let actual = fact.stamp, actual.generation != nil, original.matchesIPA(actual),
                      IPAFileFact.read(file).stamp == actual else {
                    failures.append("\(file.lastPathComponent) — \(issue)，已跳过")
                    continue
                }
            }
            do { try move(file); removed.insert(path) }
            catch { failures.append("\(file.lastPathComponent) — \(error.localizedDescription)") }
        }
        return (removed, failures)
    }

    static func trashFailureMessage(moved: Int, failures: [String]) -> String {
        let summary = "已移到废纸篓 \(moved) 份，未移走 \(failures.count) 份。"
        let details = failures.prefix(4).joined(separator: "\n")
        let more = failures.count > 4 ? "\n另有 \(failures.count - 4) 份未移走。" : ""
        return summary + "\n\n" + details + more + "\n\n请核对未移走的文件，重新选择后再试。"
    }
    struct OutputTarget {
        let url: URL
        let original: FileStamp?
        init(_ url: URL) throws { self.url = url; original = try Core.fileStamp(url) }
        func commit(_ temporary: URL, protecting input: URL? = nil, exclusive: Bool = false) throws {
            do {
                try publish(temporary, protecting: input, exclusive: exclusive)
            } catch let error as POSIXError where error.code == .EXDEV {
                try copyAcrossVolumes(temporary, protecting: input, exclusive: exclusive)
            }
        }

        // Keep the original confirmation across the entire copy. A second
        // OutputTarget created afterwards would silently accept a replacement.
        func copyAcrossVolumes(_ temporary: URL, protecting input: URL? = nil, exclusive: Bool = false,
                               copy: (URL, URL) throws -> Void = FileManager.default.copyItem(at:to:)) throws {
            let local = url.deletingLastPathComponent().appendingPathComponent(".unfairplay-save-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: local) }
            try copy(temporary, local)
            try publish(local, protecting: input, exclusive: exclusive)
            try? FileManager.default.removeItem(at: temporary)
        }

        private func publish(_ source: URL, protecting input: URL?, exclusive: Bool) throws {
            if let input, Core.sameFile(input, url) { throw DeskError("输出位置与原始 IPA 实际上是同一个文件，已停止保存。") }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
            guard try Core.fileStamp(url) == original else { throw DeskError("保存位置的文件在任务期间发生变化，请重新选择输出位置。") }
            let result = source.path.withCString { from in url.path.withCString { to in
                exclusive || original == nil ? renamex_np(from, to, UInt32(RENAME_EXCL)) : Darwin.rename(from, to)
            } }
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    enum SaveDestinationPlan {
        case directory(URL)
        case singleTarget(OutputTarget)

        static func captureSingleSave(_ url: URL, protecting input: URL) throws -> Self {
            if Core.sameFile(input, url) {
                throw DeskError("输出位置与原始 IPA 实际上是同一个文件。")
            }
            return .singleTarget(try OutputTarget(url))
        }
    }

    static func verifiedSingleTrashStamp(for file: URL, displayed: FileStamp?) -> FileStamp? {
        guard let displayed else { return nil }
        let canonical = file.standardizedFileURL
        guard let actual = IPAFileFact.read(canonical).stamp,
              displayed.matchesIPA(actual) else {
            return nil
        }
        return actual
    }
    static func modelStamp(_ directory: URL) throws -> [String: FileStamp] {
        var result: [String: FileStamp] = [:]
        result["."] = try fileStamp(directory)
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension.lowercased() == "bin" {
            result[file.lastPathComponent] = try fileStamp(file)
        }
        return result
    }
    static func verifyBundle() throws {
        #if !DESK_TESTING
        var code: SecStaticCode?
        let result = SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code)
        guard result == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), nil) == errSecSuccess else {
            throw DeskError("软件或内置工具签名校验失败，请使用完整的软件包重新安装。")
        }
        #endif
    }
    static func appID(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty && text.allSatisfy(\.isASCII) && text.allSatisfy(\.isNumber), let n = Int64(text), n > 0 { return String(n) }
        guard let url = URL(string: text), url.scheme == "https", url.host == "apps.apple.com",
              let part = url.path.split(separator: "/").last, part.hasPrefix("id") else { return nil }
        return appID(String(part.dropFirst(2)))
    }
    static func privateDirectory(_ url: URL) throws {
        if try fileStamp(url) != nil { try ordinaryDirectory(url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    static func canonicalSystemPath(_ path: String) -> String {
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { return "/private" + path }
        return path
    }
    static func ordinaryDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true,
              canonicalSystemPath(url.standardizedFileURL.path) == canonicalSystemPath(url.resolvingSymlinksInPath().standardizedFileURL.path) else {
            throw DeskError("数据目录包含符号链接或不是普通文件夹，已停止操作。")
        }
    }
    static func writeJSON(_ value: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        if a.resolvingSymlinksInPath().standardizedFileURL == b.resolvingSymlinksInPath().standardizedFileURL { return true }
        guard let x = try? FileManager.default.attributesOfItem(atPath: a.path),
              let y = try? FileManager.default.attributesOfItem(atPath: b.path),
              let inodeA = x[.systemFileNumber] as? NSNumber, let inodeB = y[.systemFileNumber] as? NSNumber,
              let deviceA = x[.systemNumber] as? NSNumber, let deviceB = y[.systemNumber] as? NSNumber else { return false }
        return inodeA == inodeB && deviceA == deviceB
    }
    static func commit(_ temporary: URL, to target: URL, protecting input: URL? = nil, exclusive: Bool = false) throws {
        try OutputTarget(target).commit(temporary, protecting: input, exclusive: exclusive)
    }
    static func modelFiles(_ url: URL, requirePrivatePermissions: Bool = true) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: url.path) else { throw DeskError("当前档案尚未初始化模型，请先初始化或导入模型。") }
        try ordinaryDirectory(url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard !requirePrivatePermissions || ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else { throw DeskError("模型目录权限过宽，请使用仅当前用户可访问的目录。") }
        let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]).filter { $0.pathExtension.lowercased() == "bin" }
        guard !files.isEmpty else { throw DeskError("尚未添加模型，请导入或初始化。") }
        guard files.count <= 256 else { throw DeskError("模型文件超过 256 个，请减少后重试。") }
        for file in files {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, FileManager.default.isReadableFile(atPath: file.path) else { throw DeskError("模型不是可读的普通文件，请检查文件所有权和权限。") }
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            guard !requirePrivatePermissions || ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else { throw DeskError("模型文件权限过宽，应为 600。") }
            guard let size = attrs[.size] as? NSNumber, size.intValue >= 16, size.intValue < 16_777_216 else { throw DeskError("模型文件大小异常。") }
            let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
            let header = try handle.read(upToCount: 16) ?? Data()
            guard header.count == 16, (Array(header.prefix(6)) == Array("FPSENR".utf8) && [UInt8(49), UInt8(50), UInt8(51)].contains(header[6]) || Array(header.prefix(8)) == Array("FPS26A4\0".utf8)), header[7] == 0 else { throw DeskError("模型格式无效或版本不受支持。") }
            let version = header[8..<12].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
            let length = header[12..<16].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
            guard [1, 2, 3].contains(version), Int(length) == size.intValue else { throw DeskError("模型已截断或版本不受支持。") }
        }
        return files
    }
    static func hasModel(_ url: URL) -> Bool { (try? modelFiles(url)) != nil }
    static func installModels(_ source: URL, to dest: URL) throws {
        let files = try modelFiles(source)
        try privateDirectory(dest)
        for file in files {
            let target = dest.appendingPathComponent(file.lastPathComponent)
            let temporary = dest.appendingPathComponent(".import-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.copyItem(at: file, to: temporary)
            try commit(temporary, to: target)
        }
    }
    static func modelHashes(in directory: URL) throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try ordinaryDirectory(directory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        var hashes: Set<String> = []
        for file in files where file.pathExtension.lowercased() == "bin" {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? Int.max) <= 16_777_216 else { throw DeskError("旧报告关联遇到异常模型文件，已停止清理。") }
            hashes.insert(SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined())
        }
        return hashes
    }
    static func associateLegacyReports(_ id: UUID, root: URL) throws {
        let reports = root.appendingPathComponent("Reports")
        guard FileManager.default.fileExists(atPath: reports.path) else { return }
        try ordinaryDirectory(reports)
        let legacy = try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.isSymbolicLinkKey]).filter { $0.pathExtension == "json" }
        guard !legacy.isEmpty else { return }
        let modelRoot = root.appendingPathComponent("Models")
        if FileManager.default.fileExists(atPath: modelRoot.path) { try ordinaryDirectory(modelRoot) }
        let own = try modelHashes(in: modelRoot.appendingPathComponent(id.uuidString))
        let siblings = FileManager.default.fileExists(atPath: modelRoot.path) ? try FileManager.default.contentsOfDirectory(at: modelRoot, includingPropertiesForKeys: nil) : []
        let others = try siblings.filter { UUID(uuidString: $0.lastPathComponent) != nil && $0.lastPathComponent.lowercased() != id.uuidString.lowercased() }.reduce(into: Set<String>()) { $0.formUnion(try modelHashes(in: $1)) }
        let unique = own.subtracting(others)
        for report in legacy {
            guard try report.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw DeskError("报告文件包含符号链接，已停止清理。") }
            guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any] else { throw DeskError("旧报告格式损坏，请先检查报告目录。") }
            let explicit = (json["account_profile_id"] as? String).flatMap(UUID.init(uuidString:))
            let digest = ((json["oracle"] as? [String: Any])?["model_sha256"] as? String)?.lowercased()
            guard explicit == id || (explicit == nil && digest.map(unique.contains) == true) else { continue }
            let dest = reports.appendingPathComponent(id.uuidString)
            try privateDirectory(dest)
            var marked = json; marked["account_profile_id"] = id.uuidString
            let target = dest.appendingPathComponent(report.lastPathComponent)
            if FileManager.default.fileExists(atPath: target.path) { throw DeskError("旧报告迁移遇到同名文件，已保留两份报告并停止操作。") }
            try writeJSON(marked, to: target)
            try FileManager.default.removeItem(at: report)
        }
    }
    @discardableResult
    static func recycleModels(in directory: URL, recycle: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws -> Bool {
        guard FileManager.default.fileExists(atPath: directory.path) else { return false }
        try ordinaryDirectory(directory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard files.contains(where: { $0.pathExtension.lowercased() == "bin" }) else { return false }
        if let id = UUID(uuidString: directory.lastPathComponent) { try associateLegacyReports(id, root: directory.deletingLastPathComponent().deletingLastPathComponent()) }
        try recycle(directory); try privateDirectory(directory); return true
    }
    static func removeAccountData(_ id: UUID, root: URL) throws {
        try ordinaryDirectory(root)
        for name in ["Models", "Sessions", "Reports"] {
            let parent = root.appendingPathComponent(name)
            if try fileStamp(parent) != nil { try ordinaryDirectory(parent) }
            let directory = parent.appendingPathComponent(name == "Sessions" ? id.uuidString.lowercased() : id.uuidString)
            if try fileStamp(directory) != nil { try ordinaryDirectory(directory) }
        }
        try associateLegacyReports(id, root: root)
        try WorkStage.removeAccountJobs(id, root: root)
        for name in ["Sessions", "Reports", "Models"] {
            let directory = root.appendingPathComponent("\(name)/\(name == "Sessions" ? id.uuidString.lowercased() : id.uuidString)")
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
    }
    static func finalizeReport(_ report: URL, output: URL, accountID: UUID) throws {
        guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any], var item = json["output"] as? [String: Any] else { throw DeskError("解密报告缺少输出记录。") }
        item["path"] = output.path; json["output"] = item; json["account_profile_id"] = accountID.uuidString
        try writeJSON(json, to: report)
    }
    static func email(in output: String) -> String? {
        for line in output.components(separatedBy: .newlines).reversed() {
            guard let start = line.firstIndex(of: "{"), let data = String(line[start...]).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["success"] as? Bool == true,
                  let email = json["email"] as? String else { continue }
            return email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return nil
    }
    static func storeFront(in output: String) -> String? {
        for line in output.components(separatedBy: .newlines).reversed() {
            guard let start = line.firstIndex(of: "{"), let data = String(line[start...]).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["success"] as? Bool == true || json["sessionRefreshed"] as? Bool == true, json["email"] is String,
                  let value = json["storeFront"] as? String else { continue }
            if let country = StorefrontRegions.validCountryCode(json["storeFrontCountry"] as? String) {
                StorefrontRegions.registerDynamic(storeFront: value, countryCode: country)
            }
            return value
        }
        return nil
    }
    static func storeFrontCountry(in output: String) -> String? {
        for line in output.components(separatedBy: .newlines).reversed() {
            guard let start = line.firstIndex(of: "{"), let data = String(line[start...]).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["success"] as? Bool == true || json["sessionRefreshed"] as? Bool == true, json["email"] is String,
                  json["storeFront"] is String else { continue }
            let sf = json["storeFront"] as? String
            let explicit = StorefrontRegions.validCountryCode(json["storeFrontCountry"] as? String)
            if let explicit { StorefrontRegions.registerDynamic(storeFront: sf, countryCode: explicit) }
            return explicit ?? StorefrontRegions.country(forStoreFront: sf)
        }
        return nil
    }
    static func refreshedSession(in output: String) -> (email: String, storeFront: String?, storeFrontCountry: String?)? {
        for line in output.components(separatedBy: .newlines).reversed() {
            guard let start = line.firstIndex(of: "{"), let data = String(line[start...]).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["sessionRefreshed"] as? Bool == true,
                  let email = (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !email.isEmpty else { continue }
            let sf = json["storeFront"] as? String
            let cc = StorefrontRegions.validCountryCode(json["storeFrontCountry"] as? String)
            if let cc { StorefrontRegions.registerDynamic(storeFront: sf, countryCode: cc) }
            return (email, sf, cc ?? StorefrontRegions.country(forStoreFront: sf))
        }
        return nil
    }
    static func operationError(title: String, hint: String?, output: String) -> String {
        let detail = output.components(separatedBy: .newlines).reversed().lazy.compactMap { line -> String? in
            if let start = line.firstIndex(of: "{"),
               let json = try? JSONSerialization.jsonObject(with: Data(line[start...].utf8)) as? [String: Any],
               let error = json["error"] as? String { return error }
            let text = line.trimmingCharacters(in: .whitespaces)
            return text.lowercased().hasPrefix("error:") ? String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces) : nil
        }.first
        return [title + "：未完成", hint, detail]
            .compactMap { $0 }.joined(separator: "\n\n")
    }
    static func hasLegacyKeychainSession(_ id: UUID) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ipatool-auth.service." + id.uuidString.lowercased(),
            kSecAttrAccount as String: "account",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
    enum SessionAvailability: String {
        case saved = "本地会话已保存"
        case legacy = "旧版会话待首次使用时迁移"
        case invalid = "本地会话文件异常"
        case missing = "未找到本地会话文件"
        case inaccessible = "无法读取本地会话状态"
        var usable: Bool { self == .saved || self == .legacy }
        var needsLogin: Bool { self == .missing || self == .invalid }
    }

    static func localSessionStatus(
        accountID: UUID,
        canDownload: Bool,
        fallbackStatus: String,
        root: URL,
        hasLegacyKeychainSession: (UUID) -> Bool = Core.hasLegacyKeychainSession
    ) -> String {
        guard canDownload else { return fallbackStatus }
        return sessionAvailability(accountID: accountID, root: root, hasLegacyKeychainSession: hasLegacyKeychainSession).rawValue
    }

    static func sessionStamp(accountID: UUID, root: URL) -> FileStamp? {
        let directory = root.appendingPathComponent("Sessions/\(accountID.uuidString.lowercased())")
        guard (try? ordinaryDirectory(directory)) != nil,
              let stamp = try? fileStamp(directory.appendingPathComponent("session-v1.enc")),
              stamp.mode & S_IFMT == S_IFREG, stamp.size > 0 else { return nil }
        return stamp
    }

    static func sessionAvailability(accountID: UUID, root: URL,
                                    hasLegacyKeychainSession: (UUID) -> Bool = Core.hasLegacyKeychainSession) -> SessionAvailability {
        let sessionDir = root.appendingPathComponent("Sessions/\(accountID.uuidString.lowercased())")
        let encryptedSession = sessionDir.appendingPathComponent("session-v1.enc")
        do {
            if try fileStamp(sessionDir) != nil {
                try ordinaryDirectory(sessionDir)
            }
            if let stamp = try fileStamp(encryptedSession) {
                return (stamp.mode & S_IFMT) == S_IFREG && stamp.size > 0 ? .saved : .invalid
            }
            let legacyFile = sessionDir.appendingPathComponent("account")
            if let legacyStamp = try fileStamp(legacyFile),
               (legacyStamp.mode & S_IFMT) == S_IFREG && legacyStamp.size > 0 {
                return .legacy
            }
            if hasLegacyKeychainSession(accountID) {
                return .legacy
            }
            return .missing
        } catch {
            return .inaccessible
        }
    }
    static func isMissingSession(in lowercaseError: String) -> Bool {
        (lowercaseError.contains("keyring") || lowercaseError.contains("failed to get account")) &&
            (lowercaseError.contains("not be found") || lowercaseError.contains("not found") || lowercaseError.contains("no such file"))
    }
    static func errorHint(_ text: String, privileged: Bool = false) -> String {
        let value = text.lowercased()
        if value.contains("updates.cdn-apple.com"), value.contains("connection refused"),
           value.contains("dial tcp 127.0.0.1:443") || value.contains("dial tcp [::1]:443") {
            return "下载 Apple 认证组件时连接到了本机，连接被拒绝。请检查 /etc/hosts、DNS 或代理是否拦截了 updates.cdn-apple.com，然后重新登录。"
        }
        if value.contains("tls handshake timeout") && (value.contains("updates.cdn-apple.com") || value.contains("remote image")) {
            return "连接 Apple 组件服务器时 TLS 握手超时。请检查网络或代理后重试，已缓存的完整分块可继续使用。"
        }
        if value.contains("read macos keychain item") { return "钥匙串读取未获授权，请在系统弹窗中允许访问后重试。" }
        if value.contains("cookie jar") || value.contains("cookiejar") {
            return "此账户的本地 Cookie 已损坏，请在账户菜单清除此账户登陆，再重新登录。"
        }
        if value.contains("encrypted account session") || value.contains("account session key is") {
            return "此账户的加密会话或密钥不可用，请在账户菜单清除此账户登陆，再重新登录。"
        }
        if value.contains("account session was cleared") { return "此账户的登录信息已清除，请重新登录。" }
        if value.contains("accepting updated app store terms") || value.contains("app store terms and conditions") {
            return "Apple 要求此账户先阅读并同意最新的 App Store 条款与条件。请先用同一个 Apple ID 在系统 App Store 或 iOS 设备上确认新条款，再回来重试（无需清除本地登录）。"
        }
        if value.contains("free app license rejected after sign-in refresh") { return "Apple 在重新验证后仍未发放免费许可。请先用同一个 Apple ID 在 App Store 点「获取」，再回来下载。" }
        if value.contains("unsupported") && (value.contains("build") || value.contains("fairplay")) { return "当前系统构建暂未受内置工具支持，请升级工具后再初始化；不要放宽校验或强行生成模型。" }
        if value.contains("license is required") { return "当前 ID 尚未取得此应用许可。若自动获取未成功，请用此 ID 在 App Store 获取或购买应用后重试，无需清除登录。" }
        if value.contains("deadline exceeded") || value.contains("client.timeout") || value.contains("i/o timeout") { return "Apple 接口响应超时，请重试。" }
        if value.contains("download received no data") { return "下载连接长时间没有收到数据，续传仍未成功，请重试。" }
        if value.contains("download account does not match") || value.contains("account does not match selected profile") { return "下载会话与所选账户不一致，请在账户操作菜单重新登录。" }
        if value.contains("incorrect apple account or password") { return "Apple 拒绝了账号或密码，请核对后重试。" }
        if value.contains("apple did not confirm sign-in") { return "请核对 Apple 账户和密码。收到本次登录的验证码后，可以选择继续验证。" }
        if value.contains("apple did not accept the password and verification code") { return "请核对密码和本次登录的六位验证码，再重新登录。" }
        if value.contains("auth code is required") { return "Apple 要求重新验证，请在账户操作菜单选择继续登录。" }
        if value.contains("store amd state is not provisioned") || value.contains("returned no store amd proof") { return "当前账户缺少商店设备认证信息，请在账户操作菜单选择继续登录。" }
        if value.contains("password token") || value.contains("token expired") || value.contains("session expired") || value.contains("failed to refresh apple login") { return "登录会话已过期，请在账户操作菜单选择继续登录。" }
        if isMissingSession(in: value) { return "这个账户档案尚未登录，请先登录此 ID。" }
        if value.contains("keychain passphrase") { return "需要解锁此账户的加密凭据库。请按提示输入解锁口令，它与 Apple ID 密码不同。" }
        if value.contains("authcode") || value.contains("2fa") || value.contains("verification") { return "需要验证 Apple 账户，请按提示输入验证码；若操作已结束，请重新登录。" }
        if value.contains("permission denied") || value.contains("operation not permitted") { return "文件或授权状态不可读取。请检查文件所有者、私有权限，以及系统授权是否完成。" }
        if value.contains("usbmuxd") || value.contains("未检测到已连接的 iphone") { return "未检测到可用的 iOS 设备连接，请通过 USB 数据线连接设备并解锁屏幕。" }
        if value.contains("信任配对") || value.contains("invalidhostid") || value.contains("userdeniedpairing") || value.contains("pairingdialog") { return "设备尚未完成信任配对，请解锁 iPhone / iPad，重新插拔数据线并轻点“信任此电脑”。" }
        if value.contains("锁屏保护") || value.contains("passwordprotected") { return "iOS 设备处于锁屏状态，请先解锁屏幕后再同步或安装。" }
        if value.contains("3u airfair") { return "连接 3u AirFair 授权服务未完成，请检查网络连接（需可访问 a1-s.3u.com / a2-s.3u.com）并确认设备已解锁。" }
        if value.contains("fairplay keybag") || value.contains("matching key") { return "设备 FairPlay Keybag 缺少对应密钥，请先将加密 IPA 转为 c1f2 永久签名并执行 3u AirFair 授权同步。" }
        if value.contains("selector") || value.contains("enrollment") && value.contains("match") { return "IPA 与所选模型的账户授权状态不匹配，请选择对应账户的模型和 IPA。" }
        if value.contains("model") { return "模型缺失、无效或与 IPA 不匹配，请查看模型状态并重新校验、导入或初始化。" }
        // Login progress can mention Keychain authorization even when it succeeded.
        if privileged && (value.contains("authorization") || value.contains("授权")) { return "管理员授权未完成，请重试初始化；取消授权不会生成新模型。" }
        return "请检查所选文件或账户后重试。"
    }
    static func isFilePermissionError(_ error: Error) -> Bool {
        let cause = error as NSError
        if cause.domain == NSPOSIXErrorDomain { return cause.code == Int(EPERM) || cause.code == Int(EACCES) }
        if cause.domain == NSCocoaErrorDomain && cause.code == NSFileReadNoPermissionError { return true }
        if let underlying = cause.userInfo[NSUnderlyingErrorKey] as? Error {
            return isFilePermissionError(underlying)
        }
        return false
    }
}
