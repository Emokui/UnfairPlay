import Foundation
import CryptoKit
import Darwin
import Security

struct DeskError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    // Keep the on-device message intact and pass the known file identities
    // alongside it, even when the operation throws before returning a URL.
    let privateFiles: [URL]
    init(_ message: String, privateFiles: [URL] = []) {
        self.message = message
        self.privateFiles = privateFiles
    }
}

enum Core {
    // Share one background check across foreground tools and model diagnostics.
    static let bundleVerification = Task.detached(priority: .userInitiated) { try verifyBundle() }
    struct FileStamp: Hashable, Codable {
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

        func matchesSourceFile(_ other: FileStamp) -> Bool {
            guard matchesRegularFile(other) else { return false }
            if let generation, let next = other.generation { return generation == next }
            return true
        }

        func matchesRemountedRegularFile(_ other: FileStamp) -> Bool {
            inode == other.inode && mode == other.mode
                && mode & S_IFMT == S_IFREG && size == other.size
                && modifiedSeconds == other.modifiedSeconds && modifiedNanos == other.modifiedNanos
        }

        // Used only after volume UUID, parent directory inode, stage inode and .desk-job marker
        // have all been re-confirmed on a remounted volume whose kernel st_dev changed.
        func matchesRemountedSourceFile(_ other: FileStamp) -> Bool {
            if matchesSourceFile(other) { return true }
            guard matchesRemountedRegularFile(other) else { return false }
            if generation != nil || other.generation != nil {
                guard let generation, let next = other.generation, generation == next else { return false }
                return true
            }
            return changedSeconds == other.changedSeconds && changedNanos == other.changedNanos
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
    struct DirectoryStamp: Codable, Hashable {
        let device: dev_t
        let inode: ino_t
        let volume: String?

        init?(_ directory: URL) {
            var info = stat()
            guard fstatat(AT_FDCWD, directory.path, &info, 0) == 0,
                  info.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = info.st_dev
            inode = info.st_ino
            volume = try? URL(fileURLWithPath: directory.path, isDirectory: true)
                .resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        }

        init?(descriptor: Int32) {
            var info = stat()
            guard fstat(descriptor, &info) == 0,
                  info.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = info.st_dev
            inode = info.st_ino
            var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(descriptor, F_GETPATH, &pathBuf) == 0 {
                let path = String(decoding: pathBuf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                volume = try? URL(fileURLWithPath: path, isDirectory: true)
                    .resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            } else {
                volume = nil
            }
        }
    }

    static func isInsideWorkDirectory(_ target: URL, forbidding forbidden: [URL] = []) -> Bool {
        let candidates = [
            target.standardizedFileURL,
            target.resolvingSymlinksInPath().standardizedFileURL,
            target.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        ]
        for candidate in candidates {
            if candidate.pathComponents.contains(where: { $0.hasPrefix(".unfairplay-work-") }) {
                return true
            }
        }
        guard !forbidden.isEmpty else { return false }
        let candidatePaths = candidates.map { canonicalSystemPath($0.path) }
        for dir in forbidden {
            let roots = Set([
                canonicalSystemPath(dir.standardizedFileURL.path),
                canonicalSystemPath(dir.resolvingSymlinksInPath().standardizedFileURL.path)
            ])
            for base in roots where !base.isEmpty {
                let prefix = base.hasSuffix("/") ? base : base + "/"
                if candidatePaths.contains(where: { $0 == base || $0.hasPrefix(prefix) }) {
                    return true
                }
            }
            if let forbiddenStamp = DirectoryStamp(dir) {
                var cursor = target.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                for _ in 0..<128 {
                    if let curStamp = DirectoryStamp(cursor),
                       curStamp.device == forbiddenStamp.device && curStamp.inode == forbiddenStamp.inode {
                        return true
                    }
                    if cursor.path == "/" || cursor.path.isEmpty { break }
                    let next = cursor.deletingLastPathComponent().standardizedFileURL
                    if next.path == cursor.path { break }
                    cursor = next
                }
            }
        }
        return false
    }

    // A successful rename consumes its source even if another writer replaces it immediately.
    struct Publication {
        let url: URL
        fileprivate let stamp: FileStamp?
        fileprivate let parent: DirectoryStamp?
        fileprivate let copiedAcrossVolumes: Bool

        init(url: URL, stamp: FileStamp?, parent: DirectoryStamp?, copiedAcrossVolumes: Bool = false) {
            self.url = url
            self.stamp = stamp
            self.parent = parent
            self.copiedAcrossVolumes = copiedAcrossVolumes
        }

        func verifiedStamp() -> FileStamp? {
            guard let stamp,
                  parent == nil || DirectoryStamp(url.deletingLastPathComponent()) == parent,
                  stamp.matchesIPA(IPAFileFact.read(url).stamp) else { return nil }
            return stamp
        }

        func verifiedAgainstSource(_ expected: FileStamp?) -> FileStamp? {
            guard let verified = verifiedStamp() else { return nil }
            guard let expected else { return verified }
            guard verified.size == expected.size else { return nil }
            if !copiedAcrossVolumes && verified.device == expected.device {
                guard verified.inode == expected.inode,
                      verified.modifiedSeconds == expected.modifiedSeconds,
                      verified.modifiedNanos == expected.modifiedNanos,
                      (expected.generation == nil || verified.generation == nil || expected.generation == verified.generation) else {
                    return nil
                }
            }
            return verified
        }
    }

    struct OutputTarget {
        let url: URL
        let original: FileStamp?
        let parent: DirectoryStamp

        init(_ url: URL, pinnedParent: DirectoryStamp? = nil, forbidding forbidden: [URL] = []) throws {
            guard !Core.isInsideWorkDirectory(url, forbidding: forbidden) else {
                throw DeskError("不能将输出位置选在临时任务目录中，请选择其他文件夹。")
            }
            let parentDir = url.deletingLastPathComponent()
            guard let currentParent = DirectoryStamp(parentDir) else {
                throw DeskError("保存文件夹不可用，请重新选择输出位置。")
            }
            if let pinnedParent, currentParent != pinnedParent {
                throw DeskError("保存目标所在文件夹在任务期间发生变化，请重新选择输出位置。")
            }
            self.url = url
            self.parent = pinnedParent ?? currentParent
            self.original = try Core.fileStamp(url)
        }

        enum Recovery { case choose(URL?), retry, abandon }

        // Cancelling a panel or rejecting a target must not start another write.
        func recover(protecting input: URL? = nil, forbidding forbidden: [URL] = [],
                     decide: () -> Recovery, invalid: (Error) -> Void) -> OutputTarget? {
            while true {
                switch decide() {
                case .retry:
                    do {
                        guard !Core.isInsideWorkDirectory(url, forbidding: forbidden) else {
                            throw DeskError("不能将输出位置选在临时任务目录中，请选择其他文件夹。")
                        }
                        return self
                    } catch {
                        invalid(error)
                    }
                case .abandon: return nil
                case .choose(nil): continue
                case .choose(let url?):
                    do {
                        if let input, Core.sameFile(input, url) {
                            throw DeskError("输出位置与原始 IPA 实际上是同一个文件，请选择其他文件名。")
                        }
                        return try OutputTarget(url, forbidding: forbidden)
                    }
                    catch { invalid(error) }
                }
            }
        }

        func commit(_ temporary: URL, protecting input: URL? = nil, forbidding forbidden: [URL] = [],
                    exclusive: Bool = false, expectedSource: FileStamp? = nil) throws {
            _ = try publishFile(temporary, protecting: input, forbidding: forbidden,
                                exclusive: exclusive, expectedSource: expectedSource)
        }

        func publishFile(_ temporary: URL, protecting input: URL? = nil, forbidding forbidden: [URL] = [],
                         exclusive: Bool = false, expectedSource: FileStamp? = nil) throws -> Publication {
            do {
                return try publish(temporary, protecting: input, forbidding: forbidden,
                                   exclusive: exclusive, expectedSource: expectedSource)
            } catch let error as POSIXError where error.code == .EXDEV {
                return try copyAcrossVolumes(temporary, protecting: input, forbidding: forbidden,
                                             exclusive: exclusive, expectedSource: expectedSource)
            }
        }

        // Keep the original confirmation across the entire copy. A second
        // OutputTarget created afterwards would silently accept a replacement.
        @discardableResult
        func copyAcrossVolumes(_ temporary: URL, protecting input: URL? = nil, forbidding forbidden: [URL] = [],
                               exclusive: Bool = false, expectedSource: FileStamp? = nil,
                               copy: ((URL, URL) throws -> Void)? = nil) throws -> Publication {
            guard !Core.isInsideWorkDirectory(url, forbidding: forbidden) else {
                throw DeskError("不能将输出位置选在临时任务目录中，已停止保存。")
            }
            let srcParentDir = temporary.deletingLastPathComponent()
            let srcFileName = temporary.lastPathComponent
            let srcDirFD = Darwin.open(srcParentDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard srcDirFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            defer { Darwin.close(srcDirFD) }
            let srcFD = srcFileName.withCString {
                Darwin.openat(srcDirFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard srcFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            defer { Darwin.close(srcFD) }
            var pinnedSrcStat = stat()
            guard Darwin.fstat(srcFD, &pinnedSrcStat) == 0,
                  pinnedSrcStat.st_mode & S_IFMT == S_IFREG else {
                throw DeskError("临时文件不可用，未保存。")
            }
            guard let initialSourceStamp = try Core.fileStamp(temporary),
                  initialSourceStamp.device == pinnedSrcStat.st_dev,
                  initialSourceStamp.inode == pinnedSrcStat.st_ino else {
                throw DeskError("待保存的临时源文件在复制前已变化，已阻止写入。")
            }
            if let expectedSource, !expectedSource.matchesSourceFile(initialSourceStamp) {
                throw DeskError("待保存的临时源文件在提交前已变化，已阻止写入。")
            }

            let parentDir = url.deletingLastPathComponent()
            let dirFD = Darwin.open(parentDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard dirFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            defer { Darwin.close(dirFD) }
            guard let liveParent = DirectoryStamp(descriptor: dirFD), liveParent == parent else {
                throw DeskError("保存目标所在文件夹在任务期间发生变化，请重新选择输出位置。")
            }
            let holderName = ".unfairplay-save-\(UUID().uuidString)"
            guard (holderName.withCString { Darwin.mkdirat(dirFD, $0, 0o700) == 0 }) else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let holderFD = holderName.withCString {
                Darwin.openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard holderFD >= 0 else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                _ = holderName.withCString { Darwin.unlinkat(dirFD, $0, AT_REMOVEDIR) }
                throw err
            }
            var holderStat = stat()
            guard Darwin.fstat(holderFD, &holderStat) == 0 else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                Darwin.close(holderFD)
                _ = holderName.withCString { Darwin.unlinkat(dirFD, $0, AT_REMOVEDIR) }
                throw err
            }
            let holderDevice = holderStat.st_dev
            let holderInode = holderStat.st_ino
            let suffix = url.pathExtension.lowercased() == "ipa" ? ".ipa" : ""
            let payloadName = "payload" + suffix
            let copyTokenAttr = "local.unfairplay.copy-token"
            let copyTokenValue = Data(UUID().uuidString.utf8)
            var pinnedPayloadStat: (dev: dev_t, ino: ino_t)?

            func payloadMatchesCopyToken() -> Bool {
                let pfd = payloadName.withCString {
                    Darwin.openat(holderFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard pfd >= 0 else { return false }
                defer { Darwin.close(pfd) }
                var buf = [UInt8](repeating: 0, count: 128)
                let length = Darwin.fgetxattr(pfd, copyTokenAttr, &buf, buf.count, 0, 0)
                guard length == copyTokenValue.count else { return false }
                return Data(buf.prefix(length)) == copyTokenValue
            }

            defer {
                var currentPayload = stat()
                let hasPayload = payloadName.withCString { fstatat(holderFD, $0, &currentPayload, AT_SYMLINK_NOFOLLOW) == 0 }
                if hasPayload {
                    if let pinned = pinnedPayloadStat {
                        if currentPayload.st_dev == pinned.dev && currentPayload.st_ino == pinned.ino {
                            _ = payloadName.withCString { Darwin.unlinkat(holderFD, $0, 0) }
                        }
                    } else if payloadMatchesCopyToken() {
                        _ = payloadName.withCString { Darwin.unlinkat(holderFD, $0, 0) }
                    }
                }
                Darwin.close(holderFD)
                var currentHolder = stat()
                let hasHolder = holderName.withCString { fstatat(dirFD, $0, &currentHolder, AT_SYMLINK_NOFOLLOW) == 0 }
                if hasHolder && currentHolder.st_dev == holderDevice && currentHolder.st_ino == holderInode {
                    _ = holderName.withCString { Darwin.unlinkat(dirFD, $0, AT_REMOVEDIR) }
                }
            }
            func sha256OfDescriptor(_ fd: Int32, expectedLength: off_t) throws -> SHA256Digest {
                let chunkSize = 256 * 1024
                var buffer = [UInt8](repeating: 0, count: chunkSize)
                var hasher = SHA256()
                var offset: off_t = 0
                while true {
                    let count = buffer.withUnsafeMutableBytes { raw -> Int in
                        Darwin.pread(fd, raw.baseAddress!, chunkSize, offset)
                    }
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if count == 0 { break }
                    hasher.update(data: buffer.prefix(count))
                    offset += off_t(count)
                }
                guard offset == expectedLength else {
                    throw DeskError("跨卷复制文件长度复核不一致，已停止保存。")
                }
                return hasher.finalize()
            }

            let local = parentDir.appendingPathComponent(holderName, isDirectory: true).appendingPathComponent(payloadName)
            if let copy {
                let taggedSource = copyTokenValue.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    return Darwin.fsetxattr(srcFD, copyTokenAttr, base, raw.count, 0, 0) == 0
                }
                defer {
                    if taggedSource {
                        _ = Darwin.fremovexattr(srcFD, copyTokenAttr, 0)
                    }
                }
                try copy(temporary, local)
                let copiedFD = payloadName.withCString {
                    Darwin.openat(holderFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard copiedFD >= 0 else {
                    throw DeskError("临时文件不可用，未保存。")
                }
                defer { Darwin.close(copiedFD) }
                var copiedStat = stat()
                guard Darwin.fstat(copiedFD, &copiedStat) == 0,
                      copiedStat.st_mode & S_IFMT == S_IFREG else {
                    throw DeskError("临时文件不可用，未保存。")
                }
                if taggedSource {
                    var buf = [UInt8](repeating: 0, count: 128)
                    let length = Darwin.fgetxattr(copiedFD, copyTokenAttr, &buf, buf.count, 0, 0)
                    guard length == copyTokenValue.count, Data(buf.prefix(length)) == copyTokenValue else {
                        throw DeskError("跨卷复制的临时载荷归属无法确认或已被替换，已停止保存。")
                    }
                    _ = Darwin.fremovexattr(copiedFD, copyTokenAttr, 0)
                }
                guard copiedStat.st_size == pinnedSrcStat.st_size else {
                    throw DeskError("跨卷复制的临时文件大小不一致，已停止保存。")
                }
                let srcDigest = try sha256OfDescriptor(srcFD, expectedLength: pinnedSrcStat.st_size)
                let dstDigest = try sha256OfDescriptor(copiedFD, expectedLength: copiedStat.st_size)
                guard srcDigest == dstDigest else {
                    throw DeskError("跨卷复制的临时文件内容校验未通过，已停止保存。")
                }
                pinnedPayloadStat = (copiedStat.st_dev, copiedStat.st_ino)
            } else {
                let dstFD = payloadName.withCString {
                    Darwin.openat(holderFD, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
                guard dstFD >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                var dstStat = stat()
                do {
                    guard Darwin.fchmod(dstFD, 0o600) == 0, Darwin.fstat(dstFD, &dstStat) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    pinnedPayloadStat = (dstStat.st_dev, dstStat.st_ino)
                    let chunkSize = 256 * 1024
                    var buffer = [UInt8](repeating: 0, count: chunkSize)
                    var readOffset: off_t = 0
                    var srcHasher = SHA256()
                    while true {
                        let readBytes = buffer.withUnsafeMutableBytes { raw -> Int in
                            Darwin.pread(srcFD, raw.baseAddress!, chunkSize, readOffset)
                        }
                        if readBytes < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        if readBytes == 0 { break }
                        srcHasher.update(data: buffer.prefix(readBytes))
                        var writeOffset = 0
                        while writeOffset < readBytes {
                            let writtenBytes = buffer.withUnsafeBytes { raw -> Int in
                                Darwin.write(dstFD, raw.baseAddress!.advanced(by: writeOffset), readBytes - writeOffset)
                            }
                            if writtenBytes < 0 {
                                if errno == EINTR { continue }
                                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                            }
                            if writtenBytes == 0 {
                                throw POSIXError(.EIO)
                            }
                            writeOffset += writtenBytes
                        }
                        readOffset += off_t(readBytes)
                    }
                    var afterSrcStat = stat()
                    guard readOffset == pinnedSrcStat.st_size,
                          Darwin.fstat(srcFD, &afterSrcStat) == 0,
                          afterSrcStat.st_dev == pinnedSrcStat.st_dev,
                          afterSrcStat.st_ino == pinnedSrcStat.st_ino,
                          afterSrcStat.st_size == pinnedSrcStat.st_size,
                          afterSrcStat.st_mtimespec.tv_sec == pinnedSrcStat.st_mtimespec.tv_sec,
                          afterSrcStat.st_mtimespec.tv_nsec == pinnedSrcStat.st_mtimespec.tv_nsec else {
                        throw DeskError("跨卷复制期间源文件发生变化，已停止保存。")
                    }
                    let dstDigest = try sha256OfDescriptor(dstFD, expectedLength: readOffset)
                    guard srcHasher.finalize() == dstDigest else {
                        throw DeskError("跨卷复制的目标文件内容复核不一致，已停止保存。")
                    }
                    guard Darwin.close(dstFD) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                } catch {
                    _ = Darwin.close(dstFD)
                    throw error
                }
            }
            var holderPathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let publishSource: URL
            if fcntl(holderFD, F_GETPATH, &holderPathBuf) == 0 {
                let resolvedHolderPath = String(decoding: holderPathBuf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                publishSource = URL(fileURLWithPath: resolvedHolderPath, isDirectory: true).appendingPathComponent(payloadName)
            } else {
                publishSource = local
            }
            guard let pinnedPayload = pinnedPayloadStat,
                  let copiedStamp = try Core.fileStamp(publishSource),
                  copiedStamp.device == pinnedPayload.dev,
                  copiedStamp.inode == pinnedPayload.ino,
                  copiedStamp.size == pinnedSrcStat.st_size else {
                throw DeskError("跨卷复制的临时文件校验未通过，已停止保存。")
            }
            let published = try publish(publishSource, protecting: input, forbidding: forbidden,
                                        exclusive: exclusive, expectedSource: copiedStamp)
            var currentSrcStat = stat()
            let stillPinnedSource = srcFileName.withCString {
                fstatat(srcDirFD, $0, &currentSrcStat, AT_SYMLINK_NOFOLLOW) == 0
            }
            if stillPinnedSource && currentSrcStat.st_dev == pinnedSrcStat.st_dev && currentSrcStat.st_ino == pinnedSrcStat.st_ino {
                _ = srcFileName.withCString { Darwin.unlinkat(srcDirFD, $0, 0) }
            }
            return Publication(url: published.url, stamp: published.stamp, parent: published.parent, copiedAcrossVolumes: true)
        }

        private func publish(_ source: URL, protecting input: URL?, forbidding forbidden: [URL],
                             exclusive: Bool, expectedSource: FileStamp? = nil) throws -> Publication {
            guard !Core.isInsideWorkDirectory(url, forbidding: forbidden) else {
                throw DeskError("不能将输出位置选在临时任务目录中，已停止保存。")
            }
            if let input, Core.sameFile(input, url) { throw DeskError("输出位置与原始 IPA 实际上是同一个文件，已停止保存。") }
            let parentDir = url.deletingLastPathComponent()
            let dirFD = Darwin.open(parentDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard dirFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            defer { Darwin.close(dirFD) }
            guard let liveParent = DirectoryStamp(descriptor: dirFD), liveParent == parent else {
                throw DeskError("保存目标所在文件夹在任务期间发生变化，请重新选择输出位置。")
            }
            var dirPathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(dirFD, F_GETPATH, &dirPathBuf) == 0 {
                let resolvedParentPath = String(decoding: dirPathBuf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                let resolvedCandidate = URL(fileURLWithPath: resolvedParentPath, isDirectory: true)
                    .appendingPathComponent(url.lastPathComponent)
                if Core.isInsideWorkDirectory(resolvedCandidate, forbidding: forbidden) {
                    throw DeskError("不能将输出位置选在临时任务目录中，已停止保存。")
                }
                if let input, Core.sameFile(input, resolvedCandidate) {
                    throw DeskError("输出位置与原始 IPA 实际上是同一个文件，已停止保存。")
                }
            }
            let srcParentDir = source.deletingLastPathComponent()
            let srcFileName = source.lastPathComponent
            let srcDirFD = Darwin.open(srcParentDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard srcDirFD >= 0 else {
                throw DeskError("临时文件不可用，未保存。")
            }
            defer { Darwin.close(srcDirFD) }
            let sourceFD = srcFileName.withCString {
                Darwin.openat(srcDirFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard sourceFD >= 0 else {
                throw DeskError("临时文件不可用，未保存。")
            }
            defer { Darwin.close(sourceFD) }
            var srcStat = stat()
            guard Darwin.fstat(sourceFD, &srcStat) == 0, srcStat.st_mode & S_IFMT == S_IFREG,
                  let preChmodStamp = try Core.fileStamp(source),
                  preChmodStamp.device == srcStat.st_dev,
                  preChmodStamp.inode == srcStat.st_ino else {
                throw DeskError("临时文件不可用，未保存。")
            }
            if let expectedSource, !expectedSource.matchesSourceFile(preChmodStamp) {
                throw DeskError("待保存的临时源文件在提交前已变化，已阻止写入。")
            }
            if (srcStat.st_mode & 0o777) != 0o600 {
                guard Darwin.fchmod(sourceFD, 0o600) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
                }
            }
            var liveSrcEntry = stat()
            let srcEntryStillMatches = srcFileName.withCString {
                fstatat(srcDirFD, $0, &liveSrcEntry, AT_SYMLINK_NOFOLLOW) == 0
            }
            guard srcEntryStillMatches,
                  liveSrcEntry.st_dev == srcStat.st_dev,
                  liveSrcEntry.st_ino == srcStat.st_ino,
                  let written = try Core.fileStamp(source),
                  written.mode & S_IFMT == S_IFREG,
                  written.device == srcStat.st_dev,
                  written.inode == srcStat.st_ino,
                  written.size == srcStat.st_size else {
                throw DeskError("临时文件不可用，未保存。")
            }
            let fileName = url.lastPathComponent
            var fdEntryStat = stat()
            let existsInDir = fileName.withCString { fstatat(dirFD, $0, &fdEntryStat, AT_SYMLINK_NOFOLLOW) == 0 }
            let errnoInDir = existsInDir ? Int32(0) : errno
            if !existsInDir && errnoInDir != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errnoInDir) ?? .EIO)
            }
            let current = try Core.fileStamp(url)
            if existsInDir {
                guard let current, current.device == fdEntryStat.st_dev, current.inode == fdEntryStat.st_ino else {
                    throw DeskError("保存目标所在文件夹在任务期间发生变化，请重新选择输出位置。")
                }
            } else if current != nil {
                throw DeskError("保存目标所在文件夹在任务期间发生变化，请重新选择输出位置。")
            }
            if current != original {
                // APFS may update ctime just after publication, even on an idle volume.
                // Only accept that drift when both IPAs have the same content generation,
                // inode, permissions, size and mtime. All other files remain strict.
                guard let original, let current, original.generation != nil, current.generation != nil,
                      original.matchesIPA(current) else {
                    throw DeskError("保存位置的文件在任务期间发生变化，请重新选择输出位置。")
                }
            }
            let result = srcFileName.withCString { fromName in fileName.withCString { toName in
                exclusive || original == nil
                    ? renameatx_np(srcDirFD, fromName, dirFD, toName, UInt32(RENAME_EXCL))
                    : Darwin.renameat(srcDirFD, fromName, dirFD, toName)
            } }
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // rename changes ctime. Pin the new ctime only on the same inode and content.
            let destination = try? Core.fileStamp(url)
            let matches = destination.map {
                written.matchesRegularFile($0) && (written.generation == nil || written.generation == $0.generation)
                    && DirectoryStamp(parentDir) == parent
            } ?? false
            return Publication(url: url, stamp: matches ? destination : nil, parent: parent)
        }
    }

    enum SaveDestinationPlan {
        case directory(URL, DirectoryStamp)
        case singleTarget(OutputTarget)

        static func captureDirectory(_ folder: URL) throws -> Self {
            guard !Core.isInsideWorkDirectory(folder) else {
                throw DeskError("不能将输出位置选在临时任务目录中，请选择其他文件夹。")
            }
            guard let stamp = DirectoryStamp(folder) else {
                throw DeskError("保存文件夹不可用，请重新选择输出位置。")
            }
            return .directory(folder, stamp)
        }

        static func captureSingleSave(_ url: URL, protecting input: URL) throws -> Self {
            if Core.sameFile(input, url) {
                throw DeskError("输出位置与原始 IPA 实际上是同一个文件。")
            }
            return .singleTarget(try OutputTarget(url))
        }
    }

    struct DeferredBatchSaveItem {
        let input: URL
        let stage: WorkStage
        let failedTarget: OutputTarget
        var lastError: String
        let sourceStamp: FileStamp?
        let registrationError: Error?

        private init(validatedInput input: URL, stage: WorkStage, failedTarget: OutputTarget,
                     lastError: String, sourceStamp: FileStamp?, registrationError: Error?) {
            self.input = input
            self.stage = stage
            self.failedTarget = failedTarget
            self.lastError = lastError
            self.sourceStamp = sourceStamp
            self.registrationError = registrationError
        }

        static func register(
            input: URL,
            inputStamp: FileStamp? = nil,
            suggestedOutputName: String? = nil,
            stage: WorkStage,
            failedTarget: OutputTarget,
            lastError: String,
            sourceStamp: FileStamp? = nil,
            alreadyRegistered: Bool = false
        ) throws -> Self {
            let captured = sourceStamp ?? (try? Core.fileStamp(stage.ipa))
            if !alreadyRegistered {
                try stage.markAwaitingSave(
                    input: input,
                    inputName: input.lastPathComponent,
                    inputStamp: inputStamp,
                    suggestedOutputName: suggestedOutputName ?? failedTarget.url.lastPathComponent,
                    sourceStamp: captured
                )
            }
            return Self(validatedInput: input, stage: stage, failedTarget: failedTarget,
                        lastError: lastError, sourceStamp: captured, registrationError: nil)
        }

        init(input: URL, stage: WorkStage, failedTarget: OutputTarget, lastError: String,
             sourceStamp: FileStamp? = nil, inputStamp: FileStamp? = nil,
             suggestedOutputName: String? = nil) {
            let captured = sourceStamp ?? (try? Core.fileStamp(stage.ipa))
            let regErr: Error?
            do {
                try stage.markAwaitingSave(
                    input: input,
                    inputName: input.lastPathComponent,
                    inputStamp: inputStamp,
                    suggestedOutputName: suggestedOutputName ?? failedTarget.url.lastPathComponent,
                    sourceStamp: captured
                )
                regErr = nil
            } catch {
                regErr = error
            }
            self.init(validatedInput: input, stage: stage, failedTarget: failedTarget,
                      lastError: lastError, sourceStamp: captured, registrationError: regErr)
        }
    }

    enum BatchSaveRecoveryDecision {
        case chooseDirectory(URL?)
        case retryOriginal
        case abandon
    }

    struct RecoveredBatchItem {
        let item: DeferredBatchSaveItem
        let publication: Publication
        let reportData: Data?
        let reportReadError: Error?
    }

    struct BatchSaveRecoveryOutcome {
        var saved: [RecoveredBatchItem] = []
        var abandoned: [DeferredBatchSaveItem] = []
        var failed: [(item: DeferredBatchSaveItem, error: Error)] = []
        var cleanupFailures: [(input: URL, error: Error)] = []
    }

    private static let pendingReportsLock = NSLock()

    private static func withPendingReportsLock<T>(root: URL, _ body: () throws -> T) rethrows -> T {
        pendingReportsLock.lock()
        defer { pendingReportsLock.unlock() }
        let pendingRoot = root.appendingPathComponent("PendingReports")
        var lockFD: Int32 = -1
        if (try? ordinaryDirectory(pendingRoot)) != nil {
            let lockURL = pendingRoot.appendingPathComponent(".pending.lock")
            let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd >= 0 {
                if flock(fd, LOCK_EX) == 0 {
                    lockFD = fd
                } else {
                    Darwin.close(fd)
                }
            }
        }
        defer {
            if lockFD >= 0 {
                _ = flock(lockFD, LOCK_UN)
                Darwin.close(lockFD)
            }
        }
        return try body()
    }

    struct PendingArchivedReport: Codable, Identifiable, Equatable {
        let id: UUID
        let accountID: UUID
        let inputName: String
        let outputPath: String
        let outputStamp: FileStamp
        let parentStamp: DirectoryStamp?
        let reportFolderPath: String
        let finalizedReportData: Data
        let createdAt: Date
    }

    struct PendingReportsReview {
        var records: [PendingArchivedReport] = []
        var damaged: [URL] = []

        var warning: String? {
            guard !damaged.isEmpty else { return nil }
            let names = damaged.prefix(3).map(\.lastPathComponent).joined(separator: "\n")
            return "有 \(damaged.count) 份待归档报告记录损坏或无法确认归属，已保留这些文件供核对。\n\(names)"
        }
    }

    static func storeRootForReportFolder(_ reportFolder: URL) -> URL {
        let parent = reportFolder.deletingLastPathComponent()
        if parent.lastPathComponent == "Reports" {
            return parent.deletingLastPathComponent()
        }
        return parent
    }

    static func pendingReportsDirectory(for accountID: UUID, root: URL) -> URL {
        root.appendingPathComponent("PendingReports/\(accountID.uuidString)")
    }

    private static func activeReportFolder(for accountID: UUID, root: URL) throws -> URL {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        if try fileStamp(canonicalRoot) != nil {
            try ordinaryDirectory(canonicalRoot)
        }
        return canonicalRoot.appendingPathComponent("Reports/\(accountID.uuidString)", isDirectory: true)
    }

    @discardableResult
    static func savePendingArchivedReport(
        id: UUID = UUID(),
        accountID: UUID,
        inputName: String,
        publication: Publication,
        outputStamp: FileStamp,
        root: URL,
        reportFolder: URL? = nil,
        finalizedReportData: Data
    ) throws -> PendingArchivedReport {
        try withPendingReportsLock(root: root) {
            let folder = pendingReportsDirectory(for: accountID, root: root)
            try privateDirectory(folder)
            try ensureMutableNode(folder, requireDirectoryWrite: true)
            let targetReportFolder = reportFolder ?? root.appendingPathComponent("Reports/\(accountID.uuidString)")
            let record = PendingArchivedReport(
                id: id,
                accountID: accountID,
                inputName: inputName,
                outputPath: publication.url.standardizedFileURL.path,
                outputStamp: outputStamp,
                parentStamp: publication.parent,
                reportFolderPath: targetReportFolder.path,
                finalizedReportData: finalizedReportData,
                createdAt: Date()
            )
            let destination = folder.appendingPathComponent("\(record.id.uuidString).json")
            if let existingStamp = try fileStamp(destination) {
                if existingStamp.mode & S_IFMT == S_IFREG,
                   let existingBytes = try? Data(contentsOf: destination),
                   let existing = try? JSONDecoder().decode(PendingArchivedReport.self, from: existingBytes),
                   existing.accountID == accountID,
                   existing.finalizedReportData == finalizedReportData {
                    return existing
                }
            }
            let encoded = try JSONEncoder().encode(record)
            let scoped = try ScopedTemporaryFile(writing: encoded, in: folder, prefix: ".pending-report-", suffix: ".json")
            defer { scoped.cleanup() }
            try commit(scoped.resolvedURL, to: destination, exclusive: true, expectedSource: scoped.createdStamp)
            guard let savedStamp = try fileStamp(destination), savedStamp.mode & S_IFMT == S_IFREG else {
                throw DeskError("待归档报告写入后未能确认落盘。")
            }
            return record
        }
    }

    static func archiveOrPersistExportedReport(
        rawReportData: Data,
        recordID: UUID,
        accountID: UUID,
        inputName: String,
        publication: Publication,
        outputStamp: FileStamp,
        root: URL
    ) -> Bool {
        let finalized: Data
        do {
            finalized = try prepareFinalizedReportData(rawReportData, output: publication.url.standardizedFileURL, accountID: accountID)
        } catch {
            return false
        }
        let reportFolder = (try? activeReportFolder(for: accountID, root: root))
            ?? root.appendingPathComponent("Reports/\(accountID.uuidString)", isDirectory: true)
        let archiveName = "\(recordID.uuidString.lowercased()).json"
        if (try? writeIdempotentPreparedReportData(finalized, to: reportFolder, fileName: archiveName)) != nil {
            return true
        }
        return (try? savePendingArchivedReport(
            id: recordID,
            accountID: accountID,
            inputName: inputName,
            publication: publication,
            outputStamp: outputStamp,
            root: root,
            reportFolder: reportFolder,
            finalizedReportData: finalized
        )) != nil
    }

    static func reviewPendingReports(for accountID: UUID, root: URL) -> PendingReportsReview {
        withPendingReportsLock(root: root) {
            var review = PendingReportsReview()
            let folder = pendingReportsDirectory(for: accountID, root: root)
            guard (try? ordinaryDirectory(folder)) != nil,
                  let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
                return review
            }
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where !file.lastPathComponent.hasPrefix(".") {
                guard file.pathExtension.lowercased() == "json",
                      let stamp = try? fileStamp(file),
                      stamp.mode & S_IFMT == S_IFREG,
                      let data = try? Data(contentsOf: file),
                      let decoded = try? JSONDecoder().decode(PendingArchivedReport.self, from: data),
                      decoded.accountID == accountID,
                      file.lastPathComponent.lowercased() == "\(decoded.id.uuidString.lowercased()).json" else {
                    review.damaged.append(file)
                    continue
                }
                review.records.append(decoded)
            }
            review.records.sort { $0.createdAt < $1.createdAt }
            return review
        }
    }

    static func pendingReports(for accountID: UUID, root: URL) -> [PendingArchivedReport] {
        reviewPendingReports(for: accountID, root: root).records
    }

    @discardableResult
    private static func writeIdempotentPreparedReportData(
        _ finalizedData: Data,
        to targetReportFolder: URL,
        fileName: String
    ) throws -> URL {
        let dest = targetReportFolder.appendingPathComponent(fileName)
        if let existingStamp = try fileStamp(dest) {
            guard existingStamp.mode & S_IFMT == S_IFREG else {
                throw DeskError("目标解密报告文件不是普通文件，已停止归档。")
            }
            if (try? Data(contentsOf: dest)) == finalizedData {
                return dest
            }
        }
        return try writePreparedReportData(finalizedData, to: targetReportFolder, fileName: fileName)
    }

    @discardableResult
    static func retryPendingReports(for accountID: UUID, root: URL) throws -> (archived: [URL], remaining: Int) {
        try withPendingReportsLock(root: root) {
            let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
            let folder = pendingReportsDirectory(for: accountID, root: canonicalRoot)
            guard try fileStamp(folder) != nil else { return ([], 0) }
            try ordinaryDirectory(folder)
            let targetReportFolder = try activeReportFolder(for: accountID, root: canonicalRoot)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { !$0.lastPathComponent.hasPrefix(".") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !files.isEmpty else { return ([], 0) }

            var archived: [URL] = []
            var firstError: Error?
            var remaining = 0
            let expectedReportDirPrefix = canonicalSystemPath(targetReportFolder.standardizedFileURL.path) + "/"

            for file in files {
                do {
                    guard file.pathExtension.lowercased() == "json" else {
                        throw DeskError("待归档目录中存在异常文件“\(file.lastPathComponent)”，已保留供手动核对。", privateFiles: [file])
                    }
                    try ensureMutableNode(folder, requireDirectoryWrite: true)
                    try ensureMutableNode(file)
                    let raw = try Data(contentsOf: file)
                    let record = try JSONDecoder().decode(PendingArchivedReport.self, from: raw)
                    guard record.accountID == accountID,
                          file.lastPathComponent.lowercased() == "\(record.id.uuidString.lowercased()).json" else {
                        throw DeskError("待归档报告的账户或记录标识不匹配，已停止写入。")
                    }
                    let outputURL = URL(fileURLWithPath: record.outputPath)
                    guard let liveStamp = IPAFileFact.read(outputURL).stamp,
                          record.outputStamp.matchesIPA(liveStamp),
                          record.parentStamp == nil || DirectoryStamp(outputURL.deletingLastPathComponent()) == record.parentStamp else {
                        throw DeskError("已保存的 IPA“\(outputURL.lastPathComponent)”已被移走或变化，无法自动关联此待归档报告；若不再需要可选择放弃待归档报告。", privateFiles: [outputURL])
                    }
                    let archiveFileName = "\(record.id.uuidString.lowercased()).json"
                    let written = try writeIdempotentPreparedReportData(
                        record.finalizedReportData,
                        to: targetReportFolder,
                        fileName: archiveFileName
                    )
                    let resolvedWrittenPath = canonicalSystemPath(written.resolvingSymlinksInPath().standardizedFileURL.path)
                    guard resolvedWrittenPath.hasPrefix(expectedReportDirPrefix),
                          let writtenStamp = try fileStamp(written),
                          writtenStamp.mode & S_IFMT == S_IFREG,
                          try Data(contentsOf: written) == record.finalizedReportData else {
                        throw DeskError("解密报告未能归档到当前账户数据目录，已保留待归档记录。")
                    }
                    if Darwin.unlink(file.path) != 0 && errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    archived.append(written)
                } catch {
                    remaining += 1
                    if firstError == nil { firstError = error }
                }
            }
            if remaining == 0,
               let leftovers = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
               leftovers.isEmpty {
                _ = Darwin.rmdir(folder.path)
            }
            if let firstError {
                throw firstError
            }
            return (archived, remaining)
        }
    }

    static func discardPendingReports(for accountID: UUID, matching confirmedIDs: Set<UUID>? = nil, root: URL) throws {
        try withPendingReportsLock(root: root) {
            let folder = pendingReportsDirectory(for: accountID, root: root)
            guard try fileStamp(folder) != nil else { return }
            try ordinaryDirectory(folder)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { !$0.lastPathComponent.hasPrefix(".") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }

            var removable: [(url: URL, stamp: FileStamp)] = []
            for file in files {
                guard file.pathExtension.lowercased() == "json",
                      let stamp = try? fileStamp(file),
                      stamp.mode & S_IFMT == S_IFREG,
                      let data = try? Data(contentsOf: file),
                      let decoded = try? JSONDecoder().decode(PendingArchivedReport.self, from: data),
                      decoded.accountID == accountID,
                      file.lastPathComponent.lowercased() == "\(decoded.id.uuidString.lowercased()).json" else {
                    // Preserve unreadable/damaged or foreign files for explicit manual inspection.
                    continue
                }
                if let confirmedIDs, !confirmedIDs.contains(decoded.id) {
                    continue
                }
                removable.append((file, stamp))
            }

            if !removable.isEmpty {
                try ensureMutableNode(folder, requireDirectoryWrite: true)
                for candidate in removable {
                    try ensureMutableNode(candidate.url)
                }
                for candidate in removable {
                    guard let live = try fileStamp(candidate.url), live == candidate.stamp else {
                        continue
                    }
                    if Darwin.unlink(candidate.url.path) != 0 && errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }

            if let leftovers = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
               leftovers.filter({ !$0.hasPrefix(".") }).isEmpty,
               (try? ensureMutableNode(folder, requireDirectoryWrite: true, requireDelete: true)) != nil {
                for hidden in leftovers {
                    _ = Darwin.unlink(folder.appendingPathComponent(hidden).path)
                }
                _ = Darwin.rmdir(folder.path)
            }
        }
    }

    struct ArchivedReportFailure: LocalizedError {
        let underlying: Error
        let retryableReportData: Data
        var errorDescription: String? { underlying.localizedDescription }
    }

    static func prepareFinalizedReportData(_ rawReportData: Data, output: URL, accountID: UUID) throws -> Data {
        guard var json = (try? JSONSerialization.jsonObject(with: rawReportData)) as? [String: Any],
              var item = json["output"] as? [String: Any] else {
            throw DeskError("解密报告缺少输出记录。")
        }
        item["path"] = output.path
        json["output"] = item
        json["account_profile_id"] = accountID.uuidString
        return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    }

    @discardableResult
    static func writePreparedReportData(_ finalizedData: Data, to reportFolder: URL,
                                        fileName: String = "\(UUID().uuidString).json") throws -> URL {
        try privateDirectory(reportFolder)
        let scoped = try ScopedTemporaryFile(writing: finalizedData, in: reportFolder,
                                             prefix: ".report-save-", suffix: ".json")
        defer { scoped.cleanup() }
        let dest = reportFolder.appendingPathComponent(fileName)
        try commit(scoped.resolvedURL, to: dest, exclusive: true, expectedSource: scoped.createdStamp)
        return dest
    }

    @discardableResult
    static func archiveDecryptedReportData(_ rawReportData: Data, output: URL,
                                           accountID: UUID, reportFolder: URL,
                                           fileName: String = "\(UUID().uuidString).json") throws -> URL {
        let finalized = try prepareFinalizedReportData(rawReportData, output: output, accountID: accountID)
        do {
            return try writePreparedReportData(finalized, to: reportFolder, fileName: fileName)
        } catch {
            throw ArchivedReportFailure(underlying: error, retryableReportData: finalized)
        }
    }

    struct BatchPublicationCandidate {
        let input: URL
        let publication: Publication
        let reportData: Data?
        let reportReadError: Error?
    }

    struct ReportArchiveFailure {
        let reportID: UUID
        let input: URL
        let savedURL: URL
        let publication: Publication
        let outputStamp: FileStamp
        let error: Error
        let retryableReportData: Data?
        let pendingReportSaved: Bool
        let pendingSaveError: Error?
    }

    struct BatchFinalizationOutcome {
        var verifiedURLs: [URL] = []
        var archivedReports: [URL] = []
        var unverified: [(input: URL, url: URL)] = []
        var reportFailures: [ReportArchiveFailure] = []
    }

    static func finalizeBatchPublications(
        _ candidates: [BatchPublicationCandidate],
        accountID: UUID? = nil,
        reportFolder: URL? = nil
    ) -> BatchFinalizationOutcome {
        var result = BatchFinalizationOutcome()
        for entry in candidates {
            let saved = entry.publication.url
            guard let verifiedStamp = entry.publication.verifiedStamp() else {
                result.unverified.append((entry.input, saved))
                continue
            }
            result.verifiedURLs.append(saved.standardizedFileURL)
            if let accountID, let reportFolder {
                let reportID = UUID()
                if let readErr = entry.reportReadError {
                    result.reportFailures.append(ReportArchiveFailure(
                        reportID: reportID, input: entry.input, savedURL: saved,
                        publication: entry.publication, outputStamp: verifiedStamp,
                        error: readErr, retryableReportData: nil,
                        pendingReportSaved: false, pendingSaveError: nil
                    ))
                } else if let rawData = entry.reportData {
                    do {
                        let archived = try archiveDecryptedReportData(
                            rawData,
                            output: saved,
                            accountID: accountID,
                            reportFolder: reportFolder,
                            fileName: "\(reportID.uuidString.lowercased()).json"
                        )
                        result.archivedReports.append(archived)
                    } catch let failure as ArchivedReportFailure {
                        let root = storeRootForReportFolder(reportFolder)
                        do {
                            _ = try savePendingArchivedReport(
                                id: reportID,
                                accountID: accountID,
                                inputName: entry.input.lastPathComponent,
                                publication: entry.publication,
                                outputStamp: verifiedStamp,
                                root: root,
                                reportFolder: reportFolder,
                                finalizedReportData: failure.retryableReportData
                            )
                            result.reportFailures.append(ReportArchiveFailure(
                                reportID: reportID, input: entry.input, savedURL: saved,
                                publication: entry.publication, outputStamp: verifiedStamp,
                                error: failure.underlying, retryableReportData: failure.retryableReportData,
                                pendingReportSaved: true, pendingSaveError: nil
                            ))
                        } catch let pendingErr {
                            result.reportFailures.append(ReportArchiveFailure(
                                reportID: reportID, input: entry.input, savedURL: saved,
                                publication: entry.publication, outputStamp: verifiedStamp,
                                error: failure.underlying, retryableReportData: failure.retryableReportData,
                                pendingReportSaved: false, pendingSaveError: pendingErr
                            ))
                        }
                    } catch {
                        result.reportFailures.append(ReportArchiveFailure(
                            reportID: reportID, input: entry.input, savedURL: saved,
                            publication: entry.publication, outputStamp: verifiedStamp,
                            error: error, retryableReportData: nil,
                            pendingReportSaved: false, pendingSaveError: nil
                        ))
                    }
                } else {
                    result.reportFailures.append(ReportArchiveFailure(
                        reportID: reportID, input: entry.input, savedURL: saved,
                        publication: entry.publication, outputStamp: verifiedStamp,
                        error: DeskError("未找到临时解密报告文件。"), retryableReportData: nil,
                        pendingReportSaved: false, pendingSaveError: nil
                    ))
                }
            }
        }
        return result
    }

    private static func snapshotStageReport(_ stage: WorkStage) -> (data: Data?, error: Error?) {
        var info = stat()
        guard lstat(stage.report.path, &info) == 0 else {
            if errno == ENOENT { return (nil, nil) }
            return (nil, POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return (nil, DeskError("临时解密报告不是普通文件。"))
        }
        do {
            return (try Data(contentsOf: stage.report), nil)
        } catch {
            return (nil, error)
        }
    }

    @MainActor
    static func recoverDeferredBatchSaves(
        _ pendingItems: [DeferredBatchSaveItem],
        resolveTarget: (URL, URL, DirectoryStamp) throws -> OutputTarget,
        commitSave: (OutputTarget, URL, URL, [URL], FileStamp?) async -> Result<Publication, Error> = { target, source, input, forbidden, expectedSource in
            Result {
                try target.publishFile(source, protecting: input, forbidding: forbidden, expectedSource: expectedSource)
            }
        },
        decide: ([DeferredBatchSaveItem]) -> BatchSaveRecoveryDecision,
        invalid: (Error) -> Void
    ) async -> BatchSaveRecoveryOutcome {
        var remaining = pendingItems
        var outcome = BatchSaveRecoveryOutcome()
        let allForbidden = pendingItems.map { $0.stage.directory }

        func inspectStagedItem(_ item: DeferredBatchSaveItem) -> WorkStage.StagedSourceInspection {
            item.stage.inspectStagedSource(expected: item.sourceStamp, label: item.input.lastPathComponent)
        }

        func cleanupConsumedOrFailedStage(_ stage: WorkStage, input: URL) {
            stage.markReadyForCleanup()
            do { try stage.cleanup() }
            catch { outcome.cleanupFailures.append((input, error)) }
        }

        while !remaining.isEmpty {
            switch decide(remaining) {
            case .chooseDirectory(nil):
                continue
            case .abandon:
                outcome.abandoned.append(contentsOf: remaining)
                for item in remaining {
                    cleanupConsumedOrFailedStage(item.stage, input: item.input)
                }
                remaining.removeAll()
                return outcome
            case .retryOriginal:
                var stillPending: [DeferredBatchSaveItem] = []
                for var item in remaining {
                    let activeSourceStamp: FileStamp
                    switch inspectStagedItem(item) {
                    case .temporarilyUnavailable(let reason):
                        item.lastError = reason
                        stillPending.append(item)
                        continue
                    case .permanentlyInvalid(let err):
                        item.lastError = err.localizedDescription
                        outcome.failed.append((item: item, error: err))
                        invalid(err)
                        cleanupConsumedOrFailedStage(item.stage, input: item.input)
                        continue
                    case .valid(let confirmed):
                        activeSourceStamp = confirmed
                    }
                    let reportSnapshot = snapshotStageReport(item.stage)
                    let forbidden = allForbidden.contains(item.stage.directory) ? allForbidden : allForbidden + [item.stage.directory]
                    let result = await commitSave(item.failedTarget, item.stage.ipa, item.input, forbidden, activeSourceStamp)
                    switch result {
                    case .success(let publication):
                        guard publication.verifiedAgainstSource(activeSourceStamp) != nil else {
                            let err = DeskError("\(item.input.lastPathComponent)：保存结果与原暂存输出不一致，已标记为未核对。")
                            outcome.failed.append((item: item, error: err))
                            invalid(err)
                            cleanupConsumedOrFailedStage(item.stage, input: item.input)
                            continue
                        }
                        outcome.saved.append(RecoveredBatchItem(
                            item: item,
                            publication: publication,
                            reportData: reportSnapshot.data,
                            reportReadError: reportSnapshot.error
                        ))
                        cleanupConsumedOrFailedStage(item.stage, input: item.input)
                    case .failure(let error):
                        switch inspectStagedItem(item) {
                        case .valid:
                            item.lastError = error.localizedDescription
                            stillPending.append(item)
                        case .temporarilyUnavailable(let reason):
                            item.lastError = reason
                            stillPending.append(item)
                        case .permanentlyInvalid(let err):
                            item.lastError = err.localizedDescription
                            outcome.failed.append((item: item, error: err))
                            invalid(err)
                            cleanupConsumedOrFailedStage(item.stage, input: item.input)
                        }
                    }
                }
                if !stillPending.isEmpty, let firstReason = stillPending.first?.lastError {
                    invalid(DeskError(firstReason))
                }
                remaining = stillPending
            case .chooseDirectory(let folder?):
                let dirStamp: DirectoryStamp
                do {
                    guard !isInsideWorkDirectory(folder, forbidding: allForbidden) else {
                        throw DeskError("不能将输出文件夹选在临时任务目录中，请选择其他文件夹。")
                    }
                    guard let captured = DirectoryStamp(folder) else {
                        throw DeskError("所选保存文件夹不可用，请选择其他文件夹。")
                    }
                    dirStamp = captured
                } catch {
                    invalid(error)
                    continue
                }
                var stillPending: [DeferredBatchSaveItem] = []
                for var item in remaining {
                    let activeSourceStamp: FileStamp
                    switch inspectStagedItem(item) {
                    case .temporarilyUnavailable(let reason):
                        item.lastError = reason
                        stillPending.append(item)
                        continue
                    case .permanentlyInvalid(let err):
                        item.lastError = err.localizedDescription
                        outcome.failed.append((item: item, error: err))
                        invalid(err)
                        cleanupConsumedOrFailedStage(item.stage, input: item.input)
                        continue
                    case .valid(let confirmed):
                        activeSourceStamp = confirmed
                    }
                    let reportSnapshot = snapshotStageReport(item.stage)
                    do {
                        let target = try resolveTarget(item.input, folder, dirStamp)
                        let forbidden = allForbidden.contains(item.stage.directory) ? allForbidden : allForbidden + [item.stage.directory]
                        guard !isInsideWorkDirectory(target.url, forbidding: forbidden) else {
                            throw DeskError("不能将输出位置选在临时任务目录中，请选择其他文件夹。")
                        }
                        if sameFile(item.input, target.url) {
                            throw DeskError("输出位置与原始 IPA 实际上是同一个文件，请选择其他文件夹。")
                        }
                        let result = await commitSave(target, item.stage.ipa, item.input, forbidden, activeSourceStamp)
                        let publication = try result.get()
                        guard publication.verifiedAgainstSource(activeSourceStamp) != nil else {
                            let err = DeskError("\(item.input.lastPathComponent)：保存结果与原暂存输出不一致，已标记为未核对。")
                            outcome.failed.append((item: item, error: err))
                            invalid(err)
                            cleanupConsumedOrFailedStage(item.stage, input: item.input)
                            continue
                        }
                        outcome.saved.append(RecoveredBatchItem(
                            item: item,
                            publication: publication,
                            reportData: reportSnapshot.data,
                            reportReadError: reportSnapshot.error
                        ))
                        cleanupConsumedOrFailedStage(item.stage, input: item.input)
                    } catch {
                        switch inspectStagedItem(item) {
                        case .valid:
                            item.lastError = error.localizedDescription
                            stillPending.append(item)
                        case .temporarilyUnavailable(let reason):
                            item.lastError = reason
                            stillPending.append(item)
                        case .permanentlyInvalid(let err):
                            item.lastError = err.localizedDescription
                            outcome.failed.append((item: item, error: err))
                            invalid(err)
                            cleanupConsumedOrFailedStage(item.stage, input: item.input)
                        }
                    }
                }
                if !stillPending.isEmpty, let firstReason = stillPending.first?.lastError {
                    invalid(DeskError(firstReason))
                }
                remaining = stillPending
            }
        }
        return outcome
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
    static let immutableFlagsMask: UInt32 = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
    private static let darwinReadOK: Int32 = 1 << 9
    private static let darwinWriteOK: Int32 = 1 << 10
    private static let darwinExecuteOK: Int32 = 1 << 11
    private static let darwinDeleteOK: Int32 = 1 << 12
    private static let darwinAppendOK: Int32 = 1 << 13
    private static let darwinRmfileOK: Int32 = 1 << 14

    private static func hasEffectiveAccess(_ url: URL, mask: Int32) -> Bool {
        faccessat(AT_FDCWD, url.path, mask, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0
    }

    static func ensureMutableNode(_ url: URL, requireDirectoryWrite: Bool = false, requireDelete: Bool? = nil) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard info.st_flags & immutableFlagsMask == 0 else {
            throw DeskError("“\(url.lastPathComponent)”带有系统不可变或追加锁定标志，请先解除文件锁定后再试。")
        }
        if requireDirectoryWrite {
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw DeskError("“\(url.lastPathComponent)”不是文件夹，已停止操作。")
            }
            try ordinaryDirectory(url)
            let dirMask = darwinReadOK | darwinWriteOK | darwinExecuteOK | darwinAppendOK | darwinRmfileOK
            guard access(url.path, R_OK | W_OK | X_OK) == 0,
                  hasEffectiveAccess(url, mask: dirMask) else {
                throw DeskError("“\(url.lastPathComponent)”文件夹缺少读写、新增或删除子项权限（可能受目录权限或扩展 ACL 限制），请检查权限后重试。")
            }
        }
        let checkDelete = requireDelete ?? !requireDirectoryWrite
        if checkDelete {
            guard hasEffectiveAccess(url, mask: darwinDeleteOK) else {
                throw DeskError("“\(url.lastPathComponent)”缺少删除或替换权限（可能受文件扩展 ACL 或上层目录权限限制），请先解除限制后再试。")
            }
        }
    }

    static func verifyRemovableTree(_ directory: URL) throws {
        try ensureMutableNode(directory, requireDirectoryWrite: true, requireDelete: true)
        let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for child in children {
            var info = stat()
            guard lstat(child.path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_flags & immutableFlagsMask == 0 else {
                throw DeskError("“\(child.lastPathComponent)”带有系统不可变或追加锁定标志，无法清理。")
            }
            guard hasEffectiveAccess(child, mask: darwinDeleteOK) else {
                throw DeskError("“\(child.lastPathComponent)”缺少删除权限（可能受扩展 ACL 限制），无法清理。")
            }
            if info.st_mode & S_IFMT == S_IFDIR {
                try verifyRemovableTree(child)
            }
        }
    }

    final class ScopedTemporaryFile {
        let url: URL
        let fileName: String
        let createdStamp: FileStamp
        private var dirFD: Int32
        private let device: dev_t
        private let inode: ino_t

        init(writing data: Data, in directory: URL, pinnedParent: DirectoryStamp? = nil,
             prefix: String = ".unfairplay-tmp-", suffix: String = "") throws {
            let openedDir = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard openedDir >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            if let pinnedParent {
                guard let live = DirectoryStamp(descriptor: openedDir), live == pinnedParent else {
                    Darwin.close(openedDir)
                    throw DeskError("保存目标所在文件夹在任务期间发生变化，请重新选择输出位置。")
                }
            }
            let name = "\(prefix)\(UUID().uuidString)\(suffix)"
            let fd = name.withCString {
                Darwin.openat(openedDir, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            guard fd >= 0 else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                Darwin.close(openedDir)
                throw err
            }
            var info = stat()
            do {
                guard Darwin.fchmod(fd, 0o600) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                        if written < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        if written == 0 {
                            throw POSIXError(.EIO)
                        }
                        offset += written
                    }
                }
                guard Darwin.fstat(fd, &info) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard Darwin.close(fd) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                _ = Darwin.close(fd)
                _ = name.withCString { Darwin.unlinkat(openedDir, $0, 0) }
                Darwin.close(openedDir)
                throw error
            }
            self.dirFD = openedDir
            self.fileName = name
            self.url = directory.appendingPathComponent(name)
            self.device = info.st_dev
            self.inode = info.st_ino
            self.createdStamp = FileStamp(
                device: info.st_dev, inode: info.st_ino, size: info.st_size, mode: info.st_mode,
                modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec
            )
        }

        var resolvedURL: URL {
            guard dirFD >= 0 else { return url }
            var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(dirFD, F_GETPATH, &buf) == 0 {
                let dirPath = String(decoding: buf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                return URL(fileURLWithPath: dirPath, isDirectory: true).appendingPathComponent(fileName)
            }
            return url
        }

        func disarm() {
            guard dirFD >= 0 else { return }
            Darwin.close(dirFD)
            dirFD = -1
        }

        func cleanup() {
            guard dirFD >= 0 else { return }
            let fd = dirFD
            dirFD = -1
            defer { Darwin.close(fd) }
            var current = stat()
            let exists = fileName.withCString { fstatat(fd, $0, &current, AT_SYMLINK_NOFOLLOW) == 0 }
            if exists && current.st_dev == device && current.st_ino == inode {
                _ = fileName.withCString { Darwin.unlinkat(fd, $0, 0) }
            }
        }

        deinit {
            cleanup()
        }
    }

    static func writePrivateTemporaryFile(_ data: Data, in directory: URL,
                                          prefix: String = ".unfairplay-tmp-", suffix: String = "") throws -> URL {
        let scoped = try ScopedTemporaryFile(writing: data, in: directory, prefix: prefix, suffix: suffix)
        let url = scoped.resolvedURL
        scoped.disarm()
        return url
    }

    static func exportDiagnosticData(_ data: Data, to target: OutputTarget,
                                     beforeCommit: ((URL) throws -> Void)? = nil) throws {
        let scoped = try ScopedTemporaryFile(writing: data, in: target.url.deletingLastPathComponent(),
                                             pinnedParent: target.parent,
                                             prefix: ".unfairplay-diag-", suffix: ".txt")
        defer { scoped.cleanup() }
        if let beforeCommit {
            try beforeCommit(scoped.url)
        }
        try target.commit(scoped.resolvedURL, expectedSource: scoped.createdStamp)
    }

    static func commit(_ temporary: URL, to target: URL, protecting input: URL? = nil,
                       forbidding forbidden: [URL] = [], exclusive: Bool = false,
                       expectedSource: FileStamp? = nil) throws {
        try OutputTarget(target, forbidding: forbidden)
            .commit(temporary, protecting: input, forbidding: forbidden,
                    exclusive: exclusive, expectedSource: expectedSource)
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
        // Include both the old and the incoming copies before replacing anything.
        if let id = UUID(uuidString: dest.lastPathComponent),
           dest.deletingLastPathComponent().lastPathComponent == "Models" {
            try reviewLegacyReports(for: [], root: dest.deletingLastPathComponent().deletingLastPathComponent(),
                                    incoming: (id, source))
        }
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
    private static let reportLock = NSLock()

    struct LegacyReportReview: Equatable {
        var migrated = 0
        var retained: [URL] = []
        var damaged: [URL] = []

        var warning: String? {
            guard !damaged.isEmpty else { return nil }
            let names = damaged.prefix(3).map(\.lastPathComponent).joined(separator: "\n")
            return "有 \(damaged.count) 份旧报告损坏或无法读取，无法确认归属。已保留这些报告原件。\n\(names)"
        }
    }

    struct AccountDeletionPreflight {
        let jobs: WorkStage.JobReview
        let reports: LegacyReportReview

        var warning: String? {
            let sections = [jobs.warning, reports.warning].compactMap { $0 }
            return sections.isEmpty ? nil : sections.joined(separator: "\n\n")
        }
    }

    static func associateLegacyReports(_ id: UUID, root: URL) throws {
        try reviewLegacyReports(for: [id], root: root)
    }

    private struct PendingReportMigration: Codable, Equatable {
        let accountID: UUID
        let fileName: String
        let sourceSHA256: String
        let targetSHA256: String
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func loadPendingReportMigrations(in root: URL) throws -> [PendingReportMigration] {
        let url = root.appendingPathComponent("pending-report-migrations.json")
        guard let stamp = try fileStamp(url) else { return [] }
        guard stamp.mode & S_IFMT == S_IFREG else {
            throw DeskError("无法读取旧报告迁移恢复记录，已停止操作。")
        }
        try ensureMutableNode(url)
        do {
            return try JSONDecoder().decode([PendingReportMigration].self, from: Data(contentsOf: url))
        } catch {
            throw DeskError("旧报告迁移恢复记录已损坏，请先检查数据目录。")
        }
    }

    private static func savePendingReportMigrations(_ entries: [PendingReportMigration], in root: URL) throws {
        let url = root.appendingPathComponent("pending-report-migrations.json")
        if entries.isEmpty {
            if try fileStamp(url) != nil {
                try ensureMutableNode(url)
                try FileManager.default.removeItem(at: url)
            }
            return
        }
        let encoded = try JSONEncoder().encode(entries)
        let scoped = try ScopedTemporaryFile(writing: encoded, in: root, prefix: ".pending-report-mig-", suffix: ".json")
        defer { scoped.cleanup() }
        try commit(scoped.resolvedURL, to: url, expectedSource: scoped.createdStamp)
    }

    // One scan across all accounts. An empty set records conflicts without moving reports.
    @discardableResult
    static func reviewLegacyReports(for ids: Set<UUID>, root: URL, incoming: (UUID, URL)? = nil,
                                    inferOwnership: Bool = true, reportDamaged: Bool = false,
                                    dryRun: Bool = false,
                                    readHashes: (URL) throws -> Set<String> = Core.modelHashes) throws -> LegacyReportReview {
        reportLock.lock()
        defer { reportLock.unlock() }
        var review = LegacyReportReview()
        let fm = FileManager.default
        let reports = root.appendingPathComponent("Reports")
        guard try fileStamp(reports) != nil else { return review }
        try ordinaryDirectory(reports)
        let legacy = try fm.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !legacy.isEmpty else { return review }

        let registry = root.appendingPathComponent("ambiguous-report-models.json")
        var ambiguous = Set<String>()
        if let stamp = try fileStamp(registry) {
            guard stamp.mode & S_IFMT == S_IFREG else { throw DeskError("无法读取旧报告归属记录，已停止清理。") }
            do {
                ambiguous = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: registry))
            } catch {
                throw DeskError("旧报告归属记录已损坏，请先检查数据目录。")
            }
        }
        let previous = ambiguous
        var owners: [String: UUID] = [:]
        func include(_ id: UUID, directory: URL) throws {
            try ordinaryDirectory(directory)
            for digest in try readHashes(directory) {
                if let other = owners[digest], other != id { ambiguous.insert(digest) }
                owners[digest] = id
            }
        }
        let models = root.appendingPathComponent("Models")
        if try fileStamp(models) != nil {
            try ordinaryDirectory(models)
            for item in try fm.contentsOfDirectory(at: models, includingPropertiesForKeys: nil) {
                if let id = UUID(uuidString: item.lastPathComponent) { try include(id, directory: item) }
            }
        }
        if let incoming { try include(incoming.0, directory: incoming.1) }
        if previous != ambiguous {
            if try fileStamp(registry) != nil {
                try ensureMutableNode(registry)
            }
            try ensureMutableNode(root, requireDirectoryWrite: true)
            if !dryRun { try writeJSON(ambiguous.sorted(), to: registry) }
        }
        guard !ids.isEmpty else { return review }

        var pendingMigrations = try loadPendingReportMigrations(in: root)

        for report in legacy {
            let stamp: FileStamp?
            do { stamp = try fileStamp(report) }
            catch { review.damaged.append(report); continue }
            guard let stamp else { continue }
            guard stamp.mode & S_IFMT == S_IFREG,
                  let data = try? Data(contentsOf: report),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                review.damaged.append(report)
                continue
            }
            let id: UUID
            if let value = json["account_profile_id"] {
                guard let uuid = (value as? String).flatMap(UUID.init(uuidString:)) else {
                    review.damaged.append(report)
                    continue
                }
                id = uuid
            } else {
                guard inferOwnership, let digest = ((json["oracle"] as? [String: Any])?["model_sha256"] as? String)?.lowercased(),
                      !ambiguous.contains(digest), let owner = owners[digest] else {
                    review.retained.append(report)
                    continue
                }
                id = owner
            }
            guard ids.contains(id) else {
                review.retained.append(report)
                continue
            }

            // Verify both parent directory writability and source report removability before writing anything.
            try ensureMutableNode(reports, requireDirectoryWrite: true)
            try ensureMutableNode(report)

            var marked = json
            marked["account_profile_id"] = id.uuidString
            let markedData = try JSONSerialization.data(withJSONObject: marked, options: [.prettyPrinted, .sortedKeys])
            let sourceDigest = sha256Hex(data)
            let targetDigest = sha256Hex(markedData)

            let dest = reports.appendingPathComponent(id.uuidString)
            let target = dest.appendingPathComponent(report.lastPathComponent)

            var canResumeExistingTarget = false
            if let targetStamp = try fileStamp(target) {
                if targetStamp.mode & S_IFMT == S_IFREG,
                   let match = pendingMigrations.first(where: {
                       $0.accountID == id && $0.fileName == report.lastPathComponent && $0.sourceSHA256 == sourceDigest
                   }),
                   let existingBytes = try? Data(contentsOf: target),
                   sha256Hex(existingBytes) == match.targetSHA256,
                   let existingJSON = (try? JSONSerialization.jsonObject(with: existingBytes)) as? [String: Any],
                   existingJSON["account_profile_id"] as? String == id.uuidString {
                    canResumeExistingTarget = true
                } else {
                    throw DeskError("旧报告迁移遇到同名文件，已保留两份报告并停止操作。")
                }
            }

            if dryRun {
                if try fileStamp(dest) != nil {
                    try ensureMutableNode(dest, requireDirectoryWrite: true)
                }
                review.migrated += 1
                continue
            }

            try privateDirectory(dest)
            try ensureMutableNode(dest, requireDirectoryWrite: true)
            if !canResumeExistingTarget {
                let record = PendingReportMigration(accountID: id, fileName: report.lastPathComponent,
                                                    sourceSHA256: sourceDigest, targetSHA256: targetDigest)
                pendingMigrations.removeAll { $0.accountID == id && $0.fileName == report.lastPathComponent }
                pendingMigrations.append(record)
                try savePendingReportMigrations(pendingMigrations, in: root)

                let scoped = try ScopedTemporaryFile(writing: markedData, in: dest, prefix: ".report-mig-", suffix: ".json")
                defer { scoped.cleanup() }
                try commit(scoped.resolvedURL, to: target, exclusive: true, expectedSource: scoped.createdStamp)
            }
            guard try fileStamp(report) == stamp else { throw DeskError("旧报告在迁移期间发生变化，已保留原文件。") }
            try fm.removeItem(at: report)
            pendingMigrations.removeAll { $0.accountID == id && $0.fileName == report.lastPathComponent }
            try savePendingReportMigrations(pendingMigrations, in: root)
            review.migrated += 1
        }
        if reportDamaged, let warning = review.warning {
            throw DeskError(warning)
        }
        return review
    }

    private static func verifyAccountDirectories(_ id: UUID, root: URL) throws {
        try ensureMutableNode(root, requireDirectoryWrite: true)
        for aux in ["ambiguous-report-models.json", "pending-report-migrations.json"] {
            let auxURL = root.appendingPathComponent(aux)
            if try fileStamp(auxURL) != nil {
                try ensureMutableNode(auxURL)
            }
        }
        for name in ["Models", "Sessions", "Reports", "PendingReports", "Jobs"] {
            let parent = root.appendingPathComponent(name)
            if try fileStamp(parent) != nil {
                try ensureMutableNode(parent, requireDirectoryWrite: true)
                _ = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            }
            guard name != "Jobs" else { continue }
            let directory = parent.appendingPathComponent(name == "Sessions" ? id.uuidString.lowercased() : id.uuidString)
            if try fileStamp(directory) != nil {
                try verifyRemovableTree(directory)
            }
        }
    }

    static func preflightAccountDeletion(_ id: UUID, root: URL) throws -> AccountDeletionPreflight {
        try verifyAccountDirectories(id, root: root)
        let jobs = try WorkStage.review(for: id, root: root, beforeDeletion: true)
        let reports = try reviewLegacyReports(for: [id], root: root, inferOwnership: false, reportDamaged: false, dryRun: true)
        return AccountDeletionPreflight(jobs: jobs, reports: reports)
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
        try verifyAccountDirectories(id, root: root)
        // Destructive cleanup must never infer a new owner from the last surviving copy.
        try reviewLegacyReports(for: [id], root: root, inferOwnership: false)
        try WorkStage.removeAccountJobs(id, root: root)
        for name in ["Sessions", "Reports", "PendingReports", "Models"] {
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
    typealias SessionRefresh = (email: String, storeFront: String?, storeFrontCountry: String?)
    static func refreshedSession(in output: String) -> SessionRefresh? {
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
            if try fileStamp(sessionDir.appendingPathComponent("cookies")) != nil { return .invalid }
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
        if value.contains("i4 airfair") || value.contains("i4.cn") { return "连接 i4 AirFair 授权服务未完成，请检查网络连接（需可访问 a2-s.i4.cn / a1-s.i4.cn）并确认设备已解锁。" }
        if value.contains("3u airfair") || value.contains("3u.com") { return "连接 3u AirFair 授权服务未完成（3u 服务可能暂不可用），可在「设备与永签」切换为「i4 (a775)」服务，或检查 a1-s.3u.com / a2-s.3u.com 网络连接。" }
        if value.contains("airfair") { return "连接 AirFair 授权服务未完成，请检查网络连接（i4: a2-s.i4.cn / 3u: a2-s.3u.com）并确认设备已解锁。" }
        if value.contains("fairplay keybag") || value.contains("matching key") { return "设备 FairPlay Keybag 缺少对应密钥，请先按当前授权通道将加密 IPA 转为 a775 (i4) 或 c1f2 (3u) 永久签名并同步对应 AirFair 授权。" }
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
