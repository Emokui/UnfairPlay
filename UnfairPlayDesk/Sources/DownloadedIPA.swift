import Foundation
import Combine
import Darwin

enum IPAFileFact: Equatable {
    case regular(Core.FileStamp), missing, denied, unavailable, unsupported

    static func read(_ url: URL) -> Self {
        guard url.isFileURL, url.pathExtension.lowercased() == "ipa" else { return .unsupported }
        do {
            guard let stamp = try Core.fileStamp(url) else { return .missing }
            return stamp.mode & S_IFMT == S_IFREG ? .regular(stamp) : .unsupported
        } catch { return Core.isFilePermissionError(error) ? .denied : .unavailable }
    }

    // Metadata alone does not establish that the chosen file can be opened.
    static func readable(_ url: URL) -> Self {
        let fact = read(url)
        guard let stamp = fact.stamp else { return fact }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case EACCES, EPERM: return .denied
            case ENOENT, ENOTDIR: return .missing
            default: return .unavailable
            }
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == stamp.device, info.st_ino == stamp.inode,
              read(url) == fact else { return .unavailable }
        return fact
    }

    var stamp: Core.FileStamp? {
        if case let .regular(stamp) = self { return stamp }
        return nil
    }

    func issue(expected: Core.FileStamp?) -> String? {
        switch self {
        case .missing: return "文件缺失或磁盘离线"
        case .denied: return "无访问权限"
        case .unavailable: return "暂时无法读取"
        case .unsupported: return "不是普通 IPA 文件"
        case let .regular(actual):
            guard let expected else { return "旧记录待确认" }
            return actual == expected ? nil : "文件已变化"
        }
    }
}

// A rescan can change a row's metadata, never the identity the user chose.
struct IPASelection: Equatable {
    private(set) var files: [URL] = []
    private(set) var stamps: [URL: Core.FileStamp] = [:]
    var expected: [String: Core.FileStamp] {
        Dictionary(stamps.map { ($0.key.path, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    @discardableResult mutating func add(_ url: URL, stamp: Core.FileStamp) -> Bool {
        let file = url.standardizedFileURL
        guard stamps[file] == nil else { return false }
        files.append(file)
        stamps[file] = stamp
        return true
    }

    mutating func remove(_ urls: Set<URL>) {
        files.removeAll { urls.contains($0) }
        for file in urls { stamps[file] = nil }
    }

    @discardableResult mutating func discardChanged(_ facts: [URL: IPAFileFact]) -> Bool {
        let changed = Set(files.filter { file in
            guard let fact = facts[file] else { return false }
            return stamps[file] != fact.stamp
        })
        guard !changed.isEmpty else { return false }
        remove(changed)
        return true
    }

    func checkedFacts() async -> [URL: IPAFileFact] {
        await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: files.map { ($0, IPAFileFact.read($0)) })
        }.value
    }
}

// Preserve the order of separate drops even if the second resolves first.
struct IPAImportQueue {
    struct Batch {
        let requested: Int
        let items: [(URL, Core.FileStamp)]
        static func inspect(_ urls: [URL], requested: Int) -> Batch {
            Batch(requested: requested, items: urls.compactMap { url in
                let file = url.standardizedFileURL
                return IPAFileFact.readable(file).stamp.map { (file, $0) }
            })
        }
    }
    private var order: [UUID] = []
    private var ready: [UUID: Batch] = [:]
    var pending: Bool { !order.isEmpty }
    mutating func begin() -> UUID {
        let ticket = UUID()
        order.append(ticket)
        return ticket
    }
    mutating func finish(_ ticket: UUID, _ batch: Batch) -> [Batch] {
        guard order.contains(ticket) else { return [] }
        ready[ticket] = batch
        var result: [Batch] = []
        while let next = order.first, let item = ready.removeValue(forKey: next) {
            order.removeFirst()
            result.append(item)
        }
        return result
    }
}

// One pending refresh per window. Never remove a saved record because a
// removable volume is unavailable, or let several timers pile up disk reads.
@MainActor final class IPAReferenceMonitor: ObservableObject {
    @Published private(set) var facts: [URL: IPAFileFact] = [:]
    typealias Reader = (Set<URL>) async -> [URL: IPAFileFact]
    private let reader: Reader
    init(reader: @escaping Reader = { paths in
        await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: paths.map { ($0, IPAFileFact.read($0)) })
        }.value
    }) { self.reader = reader }
    private var running = false
    private var queued: (Set<URL>, ([URL: IPAFileFact]) -> Void)?
    func refresh(_ paths: Set<URL>, periodic: Bool = false,
                 apply: @escaping ([URL: IPAFileFact]) -> Void = { _ in }) {
        if periodic && running { return }
        queued = (paths, apply)
        guard !running else { return }
        running = true
        Task {
            defer { running = false }
            while let (paths, apply) = queued {
                queued = nil
                let result = await reader(paths)
                guard queued == nil else { continue }
                if result != facts { facts = result }
                apply(result)
            }
        }
    }
}


struct DownloadedIPA: Codable, Identifiable {
    let url: URL
    let appName: String
    var accountID: UUID?
    var appID: String?
    var version: String?
    var bundleID: String?
    var stamp: Core.FileStamp?
    var id: String { url.standardizedFileURL.path }

    // macOS can attach extended attributes after save. That advances ctime
    // without modifying the file. Only download history tolerates this drift.
    func matchesDownload(_ current: Core.FileStamp) -> Bool {
        guard let stamp else { return false }
        return stamp.device == current.device && stamp.inode == current.inode
            && stamp.mode == current.mode && current.mode & S_IFMT == S_IFREG
            && stamp.size == current.size && stamp.modifiedSeconds == current.modifiedSeconds
            && stamp.modifiedNanos == current.modifiedNanos
    }

    private func validate(_ fact: IPAFileFact) -> (stamp: Core.FileStamp?, issue: String?) {
        if let current = fact.stamp, matchesDownload(current) { return (current, nil) }
        return (nil, fact.issue(expected: stamp))
    }

    func issue(in facts: [URL: IPAFileFact]) -> String? {
        guard let fact = facts[url.standardizedFileURL] else { return "正在核对" }
        return validate(fact).issue
    }

    func verifiedStamp(in facts: [URL: IPAFileFact]) -> Core.FileStamp? {
        guard let fact = facts[url.standardizedFileURL] else { return nil }
        return validate(fact).stamp
    }

    func verifiedFile() async -> (stamp: Core.FileStamp?, issue: String?) {
        await Task.detached(priority: .userInitiated) {
            validate(IPAFileFact.readable(url))
        }.value
    }

    func check() async -> String? { await verifiedFile().issue }

    private static let key = "savedIPADownloads"

    static func load() -> [Self] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        var seen = Set<String>()
        return ((try? JSONDecoder().decode([Self].self, from: data)) ?? []).filter {
            $0.url.isFileURL && seen.insert($0.id).inserted
        }
    }

    static func save(_ entries: [Self]) {
        if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func versionForFilename(_ version: String?, versionID: String) -> String? {
        if let value = version?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, value != "未知版本" {
            return value
        }
        return versionID.isEmpty ? nil : "版本ID-" + versionID
    }

    static func filename(for appName: String, noUpdate: Bool, version: String? = nil) -> String {
        let invalid = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        func cleaned(_ value: String) -> String {
            value.components(separatedBy: invalid).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        }
        let stem = cleaned(appName)
        let suffix = version.map(cleaned).flatMap { $0.isEmpty ? nil : "_" + $0 } ?? ""
        return (stem.isEmpty ? "应用" : stem) + suffix + (noUpdate ? "_no-update.ipa" : ".ipa")
    }

    static func unusedTarget(named filename: String, in directory: URL) throws -> Core.OutputTarget {
        let name = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var number = 1
        while true {
            let suffix = number == 1 ? "" : "-\(number)"
            let candidate = directory.appendingPathComponent(name + suffix).appendingPathExtension(ext)
            let target = try Core.OutputTarget(candidate)
            if target.original == nil { return target }
            number += 1
        }
    }
}
