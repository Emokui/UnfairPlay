import Foundation
import Darwin
import os

struct WorkStage {
    let id: UUID
    let directory: URL
    let registry: URL
    private let accountID: UUID?
    private let parentInode: ino_t?
    private let volumeUUID: String?
    private let stageInode: ino_t?
    private let cleaningRecorded: Bool
    var ipa: URL { directory.appendingPathComponent("result.ipa") }
    var report: URL { directory.appendingPathComponent("report.json") }
    private var completionMarkerURL: URL { directory.appendingPathComponent(".desk-completed.json") }

    private struct CompletionMarker: Codable {
        let id: UUID
        let account: UUID?
        let inputName: String?
        let inputPath: String?
        let inputStamp: Core.FileStamp?
        let suggestedOutputName: String?
        let sourceStamp: Core.FileStamp?
    }

    // Startup, volume mounts and account cleanup may all see the same job.
    private static let cleanupLock = OSAllocatedUnfairLock(initialState: Set<UUID>())

    private static func volume(of parent: URL) -> String? {
        try? URL(fileURLWithPath: parent.path, isDirectory: true)
            .resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    static func create(beside target: URL, writer: Store.JobWriter?, accountID: UUID? = nil) throws -> WorkStage {
        guard let writer else { throw DeskError("当前窗口只读，无法登记临时任务。请在持有资料锁的窗口操作。") }
        return try withExtendedLifetime(writer) {
            try register(beside: target, root: writer.root, accountID: accountID)
        }
    }

    #if DESK_TESTING
    // Fixtures construct isolated and deliberately broken registries.
    static func create(beside target: URL, root: URL, accountID: UUID? = nil) throws -> WorkStage {
        try register(beside: target, root: root, accountID: accountID)
    }
    #endif

    private static func register(beside target: URL, root: URL, accountID: UUID?) throws -> WorkStage {
        let id = UUID()
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath()
        guard let stamp = try Core.fileStamp(parent), stamp.mode & S_IFMT == S_IFDIR else {
            throw DeskError("保存文件夹不可用，请检查磁盘连接。")
        }
        let dir = parent.appendingPathComponent(".unfairplay-work-\(id.uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try Core.ordinaryDirectory(dir)
            let createdDirStamp = try Core.fileStamp(dir)
            let marker = dir.appendingPathComponent(".desk-job")
            try Data(id.uuidString.utf8).write(to: marker)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            let jobs = root.appendingPathComponent("Jobs")
            try Core.privateDirectory(jobs)
            let registry = jobs.appendingPathComponent("\(id.uuidString).json")
            let volume = volume(of: parent)
            var metadata: [String: Any] = ["id": id.uuidString, "path": dir.path, "pid": getpid(),
                                           "parent_inode": String(stamp.inode)]
            if let dirInode = createdDirStamp?.inode {
                metadata["stage_inode"] = String(dirInode)
            }
            metadata["volume_uuid"] = volume
            metadata["account_profile_id"] = accountID?.uuidString
            try Core.writeJSON(metadata, to: registry)
            return WorkStage(id: id, directory: dir, registry: registry, accountID: accountID,
                             parentInode: stamp.inode, volumeUUID: volume,
                             stageInode: createdDirStamp?.inode, cleaningRecorded: false)
        } catch { try? FileManager.default.removeItem(at: dir); throw error }
    }

    func cleanup() throws {
        try Self.cleanupLock.withLock { try cleanupLocked(pending: &$0) }
    }

    enum StageAvailability {
        case online
        case unavailable(String)
    }

    func stageAvailability() -> StageAvailability {
        do {
            let exists = try checkedDirectoryExists(requireMarker: true, forRemoval: false)
            return exists ? .online : .unavailable("原暂存目录不可用或已被移走，请核对原保存文件夹。")
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    enum StagedSourceInspection {
        case valid(Core.FileStamp)
        case temporarilyUnavailable(String)
        case permanentlyInvalid(Error)
    }

    func inspectStagedSource(expected: Core.FileStamp?, label: String) -> StagedSourceInspection {
        switch stageAvailability() {
        case .unavailable(let reason):
            return .temporarilyUnavailable(reason)
        case .online:
            let current: Core.FileStamp?
            do {
                current = try Core.fileStamp(ipa)
            } catch {
                return .temporarilyUnavailable(error.localizedDescription)
            }
            guard let current else {
                return .permanentlyInvalid(DeskError("\(label)：暂存结果文件已丢失，无法继续保存。"))
            }
            guard let expected else {
                return .permanentlyInvalid(DeskError("\(label)：暂存结果缺少初始文件校验快照，已阻止保存。"))
            }
            if current.device == expected.device {
                guard expected.matchesSourceFile(current) else {
                    return .permanentlyInvalid(DeskError("\(label)：暂存结果文件在等待保存期间已被替换或修改，已阻止保存。"))
                }
                return .valid(expected)
            }
            // Device ID changed (e.g., external volume unmounted and remounted in a different order).
            // Re-confirm volume UUID, parent inode, stage directory inode, and .desk-job before accepting.
            let parent = directory.deletingLastPathComponent()
            guard let expectedVolume = volumeUUID, !expectedVolume.isEmpty,
                  Self.volume(of: parent) == expectedVolume,
                  let expectedParentInode = parentInode,
                  (try? Core.fileStamp(parent))?.inode == expectedParentInode,
                  (stageInode == nil || (try? Core.fileStamp(directory))?.inode == stageInode),
                  (try? checkedDirectoryExists(requireMarker: true, forRemoval: false)) == true else {
                return .temporarilyUnavailable("\(label)：暂存盘设备号已变化且无法完整确认原卷与目录身份，已保留暂存结果供稍后核对。")
            }
            guard expected.matchesRemountedSourceFile(current) else {
                return .permanentlyInvalid(DeskError("\(label)：暂存结果文件在等待保存期间已被替换或修改，已阻止保存。"))
            }
            refreshRemountedSourceStamp(current)
            return .valid(current)
        }
    }

    private func writeCompletionMarkerLocked(_ marker: CompletionMarker) throws {
        guard (try? checkedDirectoryExists(requireMarker: true, forRemoval: false)) == true else {
            return
        }
        let encoded = try JSONEncoder().encode(marker)
        let dirFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        defer { Darwin.close(dirFD) }
        let scoped = try Core.ScopedTemporaryFile(writing: encoded, in: directory,
                                                  prefix: ".desk-completed-tmp-", suffix: ".json")
        defer { scoped.cleanup() }
        let moved = scoped.fileName.withCString { fromName in
            ".desk-completed.json".withCString { toName in
                Darwin.renameat(dirFD, fromName, dirFD, toName)
            }
        }
        if moved != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func refreshRemountedSourceStamp(_ current: Core.FileStamp) {
        Self.cleanupLock.withLock { _ in
            if (try? checkedDirectoryExists(requireMarker: true, forRemoval: false)) == true,
               let raw = try? Data(contentsOf: completionMarkerURL),
               let existing = try? JSONDecoder().decode(CompletionMarker.self, from: raw),
               existing.id == id {
                let updated = CompletionMarker(
                    id: existing.id, account: existing.account,
                    inputName: existing.inputName, inputPath: existing.inputPath,
                    inputStamp: existing.inputStamp,
                    suggestedOutputName: existing.suggestedOutputName,
                    sourceStamp: current
                )
                try? writeCompletionMarkerLocked(updated)
            }
            if (try? Core.fileStamp(registry)) != nil,
               var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: registry))) as? [String: Any],
               let stampData = try? JSONEncoder().encode(current),
               let stampObj = try? JSONSerialization.jsonObject(with: stampData) {
                json["source_stamp"] = stampObj
                try? Core.writeJSON(json, to: registry)
            }
        }
    }

    func markAwaitingSave(input: URL? = nil, inputName: String? = nil,
                          inputStamp: Core.FileStamp? = nil,
                          suggestedOutputName: String? = nil,
                          sourceStamp: Core.FileStamp? = nil) throws {
        try Self.cleanupLock.withLock { pending in
            pending.remove(id)
            let canonicalInput = input?.standardizedFileURL
            let resolvedInputName = inputName ?? canonicalInput?.lastPathComponent
            let resolvedInputPath = canonicalInput?.path
            let resolvedInputStamp = inputStamp ?? (canonicalInput.flatMap { try? Core.fileStamp($0) })
            let resolvedSourceStamp = sourceStamp ?? (try? Core.fileStamp(ipa))

            // Write local completion credential inside stage.directory first so even if Jobs/<id>.json
            // fails to write, recovery scans still recognize and preserve the completed output.
            let marker = CompletionMarker(
                id: id,
                account: accountID,
                inputName: resolvedInputName,
                inputPath: resolvedInputPath,
                inputStamp: resolvedInputStamp,
                suggestedOutputName: suggestedOutputName,
                sourceStamp: resolvedSourceStamp
            )
            try writeCompletionMarkerLocked(marker)

            guard let regStamp = try Core.fileStamp(registry), regStamp.mode & S_IFMT == S_IFREG,
                  let regData = try? Data(contentsOf: registry),
                  var json = (try? JSONSerialization.jsonObject(with: regData)) as? [String: Any] else {
                throw DeskError("无法读取临时任务登记文件，已在临时目录内保留完成凭据。")
            }
            json["awaiting_save"] = true
            json.removeValue(forKey: "ready_for_cleanup")
            if let resolvedInputName, !resolvedInputName.isEmpty {
                json["input_name"] = resolvedInputName
            }
            if let resolvedInputPath, !resolvedInputPath.isEmpty {
                json["input_path"] = resolvedInputPath
            }
            if let resolvedInputStamp,
               let inData = try? JSONEncoder().encode(resolvedInputStamp),
               let inObj = try? JSONSerialization.jsonObject(with: inData) {
                json["input_stamp"] = inObj
            }
            if let suggestedOutputName, !suggestedOutputName.isEmpty {
                json["suggested_output_name"] = suggestedOutputName
            }
            if let resolvedSourceStamp,
               let stampData = try? JSONEncoder().encode(resolvedSourceStamp),
               let stampObj = try? JSONSerialization.jsonObject(with: stampData) {
                json["source_stamp"] = stampObj
            }
            try Core.writeJSON(json, to: registry)
        }
    }

    func markReadyForCleanup() {
        Self.cleanupLock.withLock { pending in
            pending.insert(id)
            if (try? checkedDirectoryExists(requireMarker: true, forRemoval: false)) == true,
               let markerStamp = try? Core.fileStamp(completionMarkerURL),
               markerStamp.mode & S_IFMT == S_IFREG {
                try? FileManager.default.removeItem(at: completionMarkerURL)
            }
            guard (try? Core.fileStamp(registry)) != nil,
                  var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: registry))) as? [String: Any] else {
                return
            }
            json["awaiting_save"] = false
            json["ready_for_cleanup"] = true
            try? Core.writeJSON(json, to: registry)
        }
    }

    // Preflight uses the same checks as cleanup, without consuming a job.
    private func checkedDirectoryExists(requireMarker: Bool, forRemoval: Bool = false) throws -> Bool {
        let parent = directory.deletingLastPathComponent()
        guard let stamp = try Core.fileStamp(parent), stamp.mode & S_IFMT == S_IFDIR,
              parentInode == nil || stamp.inode == parentInode,
              volumeUUID == nil || Self.volume(of: parent) == volumeUUID else {
            throw DeskError("原保存文件夹不可用。请重新连接磁盘，或在账户菜单中选择「处理遗留临时任务」。")
        }
        try Core.ordinaryDirectory(parent)
        guard let dirStamp = try Core.fileStamp(directory) else {
            if requireMarker {
                throw DeskError("未找到对应的临时任务和标记，已保留登记。请核对原文件夹。")
            }
            return false
        }
        try Core.ordinaryDirectory(directory)
        guard directory.lastPathComponent == ".unfairplay-work-\(id.uuidString)" else {
            throw DeskError("临时目录标识不匹配，已停止自动清理。")
        }
        let markerURL = directory.appendingPathComponent(".desk-job")
        if let info = try Core.fileStamp(markerURL) {
            guard info.mode & S_IFMT == S_IFREG else {
                throw DeskError("无法核对临时目录标记，已保留清理记录。")
            }
            let marker = try String(contentsOf: markerURL, encoding: .utf8)
            guard marker == id.uuidString else {
                throw DeskError("临时目录标识不匹配，已停止自动清理。")
            }
        } else if cleaningRecorded,
                  let expectedStageInode = stageInode,
                  dirStamp.inode == expectedStageInode,
                  parentInode != nil, stamp.inode == parentInode,
                  (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.isEmpty == true {
            // Verified empty directory from an interrupted final rmdir step of this exact job inode.
        } else {
            throw DeskError("无法核对临时目录标记，已保留清理记录。")
        }
        if forRemoval {
            try Core.ensureMutableNode(parent, requireDirectoryWrite: true)
            try Core.verifyRemovableTree(directory)
        }
        return true
    }

    private func recordCleaningIntent(actualStageInode: ino_t) throws {
        guard try Core.fileStamp(registry) != nil else { return }
        guard var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: registry))) as? [String: Any] else {
            return
        }
        let inodeString = String(actualStageInode)
        if json["cleaning"] as? Bool == true && json["stage_inode"] as? String == inodeString {
            return
        }
        json["cleaning"] = true
        json["stage_inode"] = inodeString
        try Core.writeJSON(json, to: registry)
    }

    private func cleanupLocked(pending: inout Set<UUID>, requireMarker: Bool = false) throws {
        do {
            if try Core.fileStamp(registry) != nil {
                try Core.ensureMutableNode(registry.deletingLastPathComponent(), requireDirectoryWrite: true)
                try Core.ensureMutableNode(registry)
            }
            if try checkedDirectoryExists(requireMarker: requireMarker, forRemoval: true) {
                let dirStamp = try Core.fileStamp(directory)
                if let dirInode = dirStamp?.inode {
                    try recordCleaningIntent(actualStageInode: dirInode)
                }
                let fm = FileManager.default
                let markerURL = directory.appendingPathComponent(".desk-job")
                // Remove payload children before touching .desk-job so any mid-tree error keeps the marker intact.
                for child in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    where child.lastPathComponent != ".desk-job" {
                    try fm.removeItem(at: child)
                }
                try Core.ensureMutableNode(directory.deletingLastPathComponent(), requireDirectoryWrite: true)
                if try Core.fileStamp(markerURL) != nil {
                    try fm.removeItem(at: markerURL)
                }
                if Darwin.rmdir(directory.path) != 0 && errno != ENOENT {
                    let rmdirError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
                    if (try? Core.fileStamp(directory)) != nil {
                        try? Data(id.uuidString.utf8).write(to: markerURL)
                        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerURL.path)
                    }
                    throw rmdirError
                }
            } else {
                // A remount during cleanup should not lose the registration.
                guard try Core.fileStamp(directory) == nil else {
                    throw DeskError("清理期间磁盘重新上线，已保留任务记录，请重试。")
                }
            }
            if try Core.fileStamp(registry) != nil { try FileManager.default.removeItem(at: registry) }
            pending.remove(id)
        } catch {
            pending.insert(id)
            throw error
        }
    }

    static func recover(root: URL) throws { try sweep(root: root, account: nil) }
    static func removeAccountJobs(_ account: UUID, root: URL) throws { try sweep(root: root, account: account) }

    struct Record: Decodable, Equatable {
        let id: UUID
        let path: String
        let pid: Int32
        let account: UUID?
        let inode: String?
        let volume: String?
        let stageInode: String?
        var cleaning: Bool?
        var awaitingSave: Bool?
        var readyForCleanup: Bool?
        var inputName: String?
        var inputPath: String?
        var inputStamp: Core.FileStamp?
        var suggestedOutputName: String?
        var sourceStamp: Core.FileStamp?
        enum CodingKeys: String, CodingKey {
            case id, path, pid, cleaning
            case account = "account_profile_id", inode = "parent_inode", volume = "volume_uuid", stageInode = "stage_inode"
            case awaitingSave = "awaiting_save", readyForCleanup = "ready_for_cleanup"
            case inputName = "input_name", inputPath = "input_path", inputStamp = "input_stamp"
            case suggestedOutputName = "suggested_output_name", sourceStamp = "source_stamp"
        }
        var directory: URL { URL(fileURLWithPath: path, isDirectory: true) }
        var isAwaitingUserSave: Bool {
            awaitingSave == true && readyForCleanup != true && cleaning != true
        }
        var suggestedExportFilename: String {
            if let suggested = suggestedOutputName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !suggested.isEmpty,
               suggested != inputName {
                return suggested
            }
            if let raw = inputName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                let stem: String
                if raw.lowercased().hasSuffix(".ipa"), raw.count > 4 {
                    stem = String(raw.dropLast(4))
                } else {
                    stem = raw
                }
                let candidate = "\(stem).recovered.ipa"
                if candidate != raw { return candidate }
            }
            return "RecoveredResult.ipa"
        }

        func matchesIdentity(of other: Record) -> Bool {
            id == other.id && path == other.path && pid == other.pid
                && account == other.account && inode == other.inode
                && volume == other.volume && stageInode == other.stageInode
        }

        fileprivate func isActive(pending: Set<UUID>) -> Bool {
            if pid == getpid() { return !pending.contains(id) }
            return kill(pid, 0) == 0 || errno != ESRCH
        }

        fileprivate func stage(registry: URL, parent: URL? = nil) -> WorkStage {
            WorkStage(id: id, directory: parent?.appendingPathComponent(directory.lastPathComponent) ?? directory,
                      registry: registry, accountID: account,
                      parentInode: inode.flatMap(ino_t.init), volumeUUID: volume,
                      stageInode: stageInode.flatMap(ino_t.init), cleaningRecorded: cleaning == true)
        }
    }

    private static func hydrateFromCompletionMarker(_ record: inout Record, registryFile: URL) {
        guard record.readyForCleanup != true, record.cleaning != true else { return }
        let needsHydration = record.awaitingSave != true
            || record.sourceStamp == nil
            || record.inputPath == nil
            || record.inputStamp == nil
        guard needsHydration else { return }
        let probeStage = record.stage(registry: registryFile)
        guard (try? probeStage.checkedDirectoryExists(requireMarker: true, forRemoval: false)) == true,
              let ipaStamp = try? Core.fileStamp(probeStage.ipa),
              ipaStamp.mode & S_IFMT == S_IFREG,
              let markerStamp = try? Core.fileStamp(probeStage.completionMarkerURL),
              markerStamp.mode & S_IFMT == S_IFREG,
              let markerData = try? Data(contentsOf: probeStage.completionMarkerURL),
              let marker = try? JSONDecoder().decode(CompletionMarker.self, from: markerData),
              marker.id == record.id,
              (record.account == nil || marker.account == nil || marker.account == record.account) else {
            return
        }
        let wasMissingAwaitingFlag = record.awaitingSave != true
        record.awaitingSave = true
        if record.inputName == nil { record.inputName = marker.inputName }
        if record.inputPath == nil { record.inputPath = marker.inputPath }
        if record.inputStamp == nil { record.inputStamp = marker.inputStamp }
        if record.suggestedOutputName == nil { record.suggestedOutputName = marker.suggestedOutputName }
        if record.sourceStamp == nil { record.sourceStamp = marker.sourceStamp }

        if wasMissingAwaitingFlag, !record.isActive(pending: []),
           let regData = try? Data(contentsOf: registryFile),
           var json = (try? JSONSerialization.jsonObject(with: regData)) as? [String: Any] {
            json["awaiting_save"] = true
            json.removeValue(forKey: "ready_for_cleanup")
            if let name = record.inputName { json["input_name"] = name }
            if let path = record.inputPath { json["input_path"] = path }
            if let suggested = record.suggestedOutputName { json["suggested_output_name"] = suggested }
            if let inStamp = record.inputStamp,
               let data = try? JSONEncoder().encode(inStamp),
               let obj = try? JSONSerialization.jsonObject(with: data) {
                json["input_stamp"] = obj
            }
            if let srcStamp = record.sourceStamp,
               let data = try? JSONEncoder().encode(srcStamp),
               let obj = try? JSONSerialization.jsonObject(with: data) {
                json["source_stamp"] = obj
            }
            try? Core.writeJSON(json, to: registryFile)
        }
    }

    private static func readRecord(_ file: URL) throws -> Record {
        guard let stamp = try Core.fileStamp(file), stamp.mode & S_IFMT == S_IFREG,
              var record = try? JSONDecoder().decode(Record.self, from: Data(contentsOf: file)),
              record.pid > 0, record.path.hasPrefix("/"),
              record.directory.lastPathComponent == ".unfairplay-work-\(record.id.uuidString)",
              record.inode == nil || record.inode.flatMap(ino_t.init) != nil,
              record.stageInode == nil || record.stageInode.flatMap(ino_t.init) != nil,
              file.lastPathComponent == "\(record.id.uuidString).json" else {
            throw DeskError("临时任务记录损坏，请检查 Jobs 目录。")
        }
        hydrateFromCompletionMarker(&record, registryFile: file)
        return record
    }

    struct JobReview {
        var records: [Record] = []
        var damaged: [URL] = []

        var warning: String? {
            guard !damaged.isEmpty else { return nil }
            let names = damaged.prefix(3).map(\.lastPathComponent).joined(separator: "\n")
            return "有 \(damaged.count) 条临时任务登记损坏或无法读取，无法确认归属。已保留这些登记及对应文件。\n\(names)"
        }
    }

    private static func inventory(in folder: URL) throws -> JobReview {
        var review = JobReview()
        guard try Core.fileStamp(folder) != nil else { return review }
        try Core.ordinaryDirectory(folder)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            do { review.records.append(try readRecord(file)) }
            catch { review.damaged.append(file) }
        }
        return review
    }

    static func review(for account: UUID, root: URL, beforeDeletion: Bool = false) throws -> JobReview {
        try cleanupLock.withLock { pending in
            let folder = root.appendingPathComponent("Jobs")
            var result = try inventory(in: folder)
            if beforeDeletion, try Core.fileStamp(folder) != nil {
                try Core.ensureMutableNode(folder, requireDirectoryWrite: true)
            }
            result.records = try result.records.filter { record in
                guard record.account == account else { return false }
                let active = record.isActive(pending: pending)
                if beforeDeletion {
                    guard !active else { throw DeskError("此账户仍有任务正在运行，请稍后再删除。") }
                    let file = folder.appendingPathComponent("\(record.id.uuidString).json")
                    try Core.ensureMutableNode(file)
                    _ = try record.stage(registry: file).checkedDirectoryExists(requireMarker: false, forRemoval: true)
                }
                return !active
            }.sorted { $0.path < $1.path }
            return result
        }
    }

    static func unresolved(for account: UUID, root: URL) throws -> [Record] {
        try review(for: account, root: root).records
    }

    static func reviewUnscoped(root: URL) throws -> JobReview {
        try cleanupLock.withLock { pending in
            let folder = root.appendingPathComponent("Jobs")
            var result = try inventory(in: folder)
            result.records = result.records.filter { record in
                record.account == nil && !record.isActive(pending: pending)
            }.sorted { $0.path < $1.path }
            return result
        }
    }

    static func awaitingSaveRecords(for account: UUID? = nil, unscopedOnly: Bool = false, root: URL) throws -> [Record] {
        try cleanupLock.withLock { pending in
            let folder = root.appendingPathComponent("Jobs")
            let result = try inventory(in: folder)
            return result.records.filter { record in
                if unscopedOnly {
                    guard record.account == nil else { return false }
                } else if let account, record.account != account {
                    return false
                }
                return record.isAwaitingUserSave && !record.isActive(pending: pending)
            }.sorted { $0.path < $1.path }
        }
    }

    static func exportAwaitingSave(_ record: Record, to target: Core.OutputTarget,
                                   locatedParent: URL? = nil, root: URL) throws -> Core.Publication {
        let folder = root.appendingPathComponent("Jobs")
        try Core.ordinaryDirectory(folder)
        let file = folder.appendingPathComponent("\(record.id.uuidString).json")
        let (stage, currentRecord): (WorkStage, Record) = try cleanupLock.withLock { pending in
            let latest = try readRecord(file)
            guard latest.matchesIdentity(of: record), latest.isAwaitingUserSave else {
                throw DeskError("待保存的临时任务记录已变化，请重新核对。")
            }
            guard !latest.isActive(pending: pending) || latest.pid == getpid() else {
                throw DeskError("此临时任务仍在另一个进程中处理，请稍后再试。")
            }
            if locatedParent != nil {
                guard latest.inode != nil, latest.volume != nil else {
                    throw DeskError("旧记录缺少磁盘或目录标识，无法确认新位置。")
                }
            }
            let resolvedStage = latest.stage(registry: file, parent: locatedParent?.standardizedFileURL)
            guard try resolvedStage.checkedDirectoryExists(requireMarker: true, forRemoval: false) else {
                throw DeskError("未找到待保存的临时任务目录，请核对磁盘连接或文件夹位置。")
            }
            return (resolvedStage, latest)
        }

        let verifiedSourceStamp: Core.FileStamp
        switch stage.inspectStagedSource(expected: currentRecord.sourceStamp,
                                         label: currentRecord.inputName ?? "待保存结果") {
        case .valid(let confirmed):
            verifiedSourceStamp = confirmed
        case .temporarilyUnavailable(let reason):
            throw DeskError(reason)
        case .permanentlyInvalid:
            throw DeskError("待保存的临时源文件在提交前已变化，已阻止写入。")
        }

        let protectedInputURL = currentRecord.inputPath.map { URL(fileURLWithPath: $0) }
        if let protectedInputURL, Core.sameFile(protectedInputURL, target.url) {
            throw DeskError("输出位置与原始 IPA 实际上是同一个文件，已停止保存。")
        }
        if let recordedInputStamp = currentRecord.inputStamp {
            let liveDestStamp = try? Core.fileStamp(target.url)
            for candidate in [target.original, liveDestStamp].compactMap({ $0 }) {
                if (candidate.device == recordedInputStamp.device && candidate.inode == recordedInputStamp.inode)
                    || recordedInputStamp.matchesRemountedSourceFile(candidate) {
                    throw DeskError("输出位置与原始输入 IPA 是同一个文件（或硬链接），已阻止覆盖原件。")
                }
            }
        }
        let requireExclusiveNewTarget = (currentRecord.inputPath == nil && currentRecord.inputStamp == nil)
        if requireExclusiveNewTarget {
            guard target.original == nil, try Core.fileStamp(target.url) == nil else {
                throw DeskError("此旧版待保存记录缺少原始输入文件标识，为防止误覆盖原件，请另存为不存在的新文件名。")
            }
        }

        let stagedReportData: Data?
        var reportStat = stat()
        if lstat(stage.report.path, &reportStat) == 0 {
            guard reportStat.st_mode & S_IFMT == S_IFREG else {
                throw DeskError("临时解密报告不是普通文件，已停止导出。")
            }
            stagedReportData = try Data(contentsOf: stage.report)
        } else if errno == ENOENT {
            stagedReportData = nil
        } else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let publication = try target.publishFile(stage.ipa,
                                                 protecting: protectedInputURL,
                                                 forbidding: [stage.directory],
                                                 exclusive: requireExclusiveNewTarget,
                                                 expectedSource: verifiedSourceStamp)
        guard let verifiedOutputStamp = publication.verifiedStamp() else {
            throw DeskError("导出后目标文件校验未通过，未自动清理原暂存记录。")
        }

        if let rawReportData = stagedReportData, let accountID = currentRecord.account {
            let reportStored = Core.archiveOrPersistExportedReport(
                rawReportData: rawReportData,
                recordID: currentRecord.id,
                accountID: accountID,
                inputName: currentRecord.inputName ?? publication.url.lastPathComponent,
                publication: publication,
                outputStamp: verifiedOutputStamp,
                root: root
            )
            guard reportStored else {
                throw DeskError("IPA 已导出为“\(publication.url.lastPathComponent)”，但正式报告目录与待归档目录均写入失败，已保留原临时目录中的解密报告以免丢失。", privateFiles: [publication.url])
            }
        }

        stage.markReadyForCleanup()
        try stage.cleanup()
        return publication
    }

    enum Recovery { case locate(URL), forgetMissing }
    static func resolve(_ record: Record, account: UUID?, root: URL, action: Recovery) throws {
        try cleanupLock.withLock { pending in
            let folder = root.appendingPathComponent("Jobs")
            try Core.ordinaryDirectory(folder)
            let file = folder.appendingPathComponent("\(record.id.uuidString).json")
            let latest = try readRecord(file)
            guard latest.matchesIdentity(of: record), latest.account == account, !latest.isActive(pending: pending) else {
                throw DeskError("临时任务记录已变化或任务仍在运行，请重新核对。")
            }
            switch action {
            case .locate(let parent):
                guard latest.inode != nil, latest.volume != nil else {
                    throw DeskError("旧记录缺少磁盘或目录标识，无法确认新位置。")
                }
                // cleanupLocked verifies volume, parent identity and the task marker.
                try latest.stage(registry: file, parent: parent.standardizedFileURL).cleanupLocked(pending: &pending, requireMarker: true)
            case .forgetMissing:
                guard try Core.fileStamp(latest.directory) == nil else {
                    throw DeskError("原位置仍有临时目录，请先核对目录内容，不能直接解除登记。")
                }
                // Explicit user action. Never remove files on a missing or relocated volume.
                try FileManager.default.removeItem(at: file)
                pending.remove(latest.id)
            }
        }
    }

    private static func sweep(root: URL, account: UUID?) throws {
        try cleanupLock.withLock { pending in
            try sweepLocked(root: root, account: account, pending: &pending)
        }
    }

    private static func sweepLocked(root: URL, account: UUID?, pending: inout Set<UUID>) throws {
        let jobs = root.appendingPathComponent("Jobs")
        let review = try inventory(in: jobs)
        var firstFailure: Error?
        for record in review.records {
            if let account, record.account != account { continue }
            // Never auto-delete completed outputs that are still awaiting user save on startup or volume remount.
            if account == nil && record.isAwaitingUserSave { continue }
            let file = jobs.appendingPathComponent("\(record.id.uuidString).json")
            do {
                if record.isActive(pending: pending) {
                    if account == nil { continue }
                    guard record.pid == getpid() else { throw DeskError("此账户仍有另一个实例的任务正在运行，暂不能删除。") }
                }
                let latest = try readRecord(file)
                if account == nil && latest.isAwaitingUserSave { continue }
                guard latest.matchesIdentity(of: record) else {
                    throw DeskError("临时任务登记已变化，已保留任务，请重新核对。")
                }
                try latest.stage(registry: file).cleanupLocked(pending: &pending)
            } catch {
                // One offline drive must not block recovery of other jobs.
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
        // Unknown ownership must never cause deletion of those files. Global
        // maintenance reports them; scoped deletion warns before revocation.
        if account == nil, let warning = review.warning { throw DeskError(warning) }
    }
}
