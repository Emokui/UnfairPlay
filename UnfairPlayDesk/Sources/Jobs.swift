import Foundation
import Darwin

struct WorkStage {
    let id: UUID
    let directory: URL
    let registry: URL
    private let parentInode: ino_t?
    private let volumeUUID: String?
    var ipa: URL { directory.appendingPathComponent("result.ipa") }
    var report: URL { directory.appendingPathComponent("report.json") }

    // Startup, volume mounts and account cleanup may all see the same job.
    private static let cleanupLock = NSLock()
    private static var pending = Set<UUID>()

    private static func volume(of parent: URL) -> String? {
        try? URL(fileURLWithPath: parent.path, isDirectory: true)
            .resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    static func create(beside target: URL, root: URL, accountID: UUID? = nil) throws -> WorkStage {
        let id = UUID()
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath()
        guard let stamp = try Core.fileStamp(parent), stamp.mode & S_IFMT == S_IFDIR else {
            throw DeskError("保存文件夹不可用，请检查磁盘连接。")
        }
        let dir = parent.appendingPathComponent(".unfairplay-work-\(id.uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try Core.ordinaryDirectory(dir)
            let marker = dir.appendingPathComponent(".desk-job")
            try Data(id.uuidString.utf8).write(to: marker)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            let jobs = root.appendingPathComponent("Jobs")
            try Core.privateDirectory(jobs)
            let registry = jobs.appendingPathComponent("\(id.uuidString).json")
            let volume = volume(of: parent)
            var metadata: [String: Any] = ["id": id.uuidString, "path": dir.path, "pid": getpid(),
                                           "parent_inode": String(stamp.inode)]
            metadata["volume_uuid"] = volume
            metadata["account_profile_id"] = accountID?.uuidString
            try Core.writeJSON(metadata, to: registry)
            return WorkStage(id: id, directory: dir, registry: registry, parentInode: stamp.inode, volumeUUID: volume)
        } catch { try? FileManager.default.removeItem(at: dir); throw error }
    }

    func cleanup() throws {
        try Self.cleanupLock.withLock { try cleanupLocked() }
    }

    private func cleanupLocked() throws {
        do {
            if try Core.fileStamp(directory) != nil {
                try Core.ordinaryDirectory(directory)
                let marker = try String(contentsOf: directory.appendingPathComponent(".desk-job"), encoding: .utf8)
                guard marker == id.uuidString, directory.lastPathComponent == ".unfairplay-work-\(id.uuidString)" else {
                    throw DeskError("临时目录标识不匹配，已停止自动清理。")
                }
                try FileManager.default.removeItem(at: directory)
            } else {
                // ENOENT alone can also mean the whole volume disappeared.
                let parent = directory.deletingLastPathComponent()
                guard let stamp = try Core.fileStamp(parent), stamp.mode & S_IFMT == S_IFDIR,
                      parentInode == nil || stamp.inode == parentInode,
                      volumeUUID == nil || Self.volume(of: parent) == volumeUUID else {
                    throw DeskError("原保存文件夹不可用，已保留清理记录。请重新连接磁盘后重试。")
                }
                try Core.ordinaryDirectory(parent)
                guard try Core.fileStamp(directory) == nil else {
                    throw DeskError("清理期间磁盘重新上线，已保留任务记录，请重试。")
                }
            }
            if try Core.fileStamp(registry) != nil { try FileManager.default.removeItem(at: registry) }
            Self.pending.remove(id)
        } catch {
            Self.pending.insert(id)
            throw error
        }
    }

    static func recover(root: URL) throws { try sweep(root: root, account: nil) }
    static func removeAccountJobs(_ account: UUID, root: URL) throws { try sweep(root: root, account: account) }

    private static func sweep(root: URL, account: UUID?) throws {
        cleanupLock.lock()
        defer { cleanupLock.unlock() }
        let jobs = root.appendingPathComponent("Jobs")
        guard try Core.fileStamp(jobs) != nil else { return }
        try Core.ordinaryDirectory(jobs)
        var firstFailure: Error?
        for file in try FileManager.default.contentsOfDirectory(at: jobs, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            do {
                let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
                if let account, (json?["account_profile_id"] as? String).flatMap(UUID.init(uuidString:)) != account { continue }
                guard let value = json?["id"] as? String, let id = UUID(uuidString: value),
                      let path = json?["path"] as? String, let pid = json?["pid"] as? Int32, pid > 0,
                      file.deletingPathExtension().lastPathComponent == id.uuidString else {
                    throw DeskError("临时任务记录损坏，请检查 Jobs 目录。")
                }
                if kill(pid, 0) == 0 || errno != ESRCH {
                    if account == nil && !(pid == getpid() && pending.contains(id)) { continue }
                    guard pid == getpid() else { throw DeskError("此账户仍有另一个实例的任务正在运行，暂不能删除。") }
                }
                let inode = (json?["parent_inode"] as? String).flatMap(ino_t.init)
                let job = WorkStage(id: id, directory: URL(fileURLWithPath: path), registry: file,
                                    parentInode: inode, volumeUUID: json?["volume_uuid"] as? String)
                try job.cleanupLocked()
            } catch {
                // One offline drive must not block recovery of other jobs.
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }
}
