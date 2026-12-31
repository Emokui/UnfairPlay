import Foundation
import Combine
import Darwin

enum IPAFileFact: Equatable {
    case regular(Core.FileStamp), missing, denied, unavailable, unverifiedFolder, unsupported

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
        let current = read(url)
        guard fstat(fd, &info) == 0, info.st_dev == stamp.device, info.st_ino == stamp.inode,
              stamp.matchesIPA(current.stamp) else { return .unavailable }
        return current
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
        case .unverifiedFolder: return "无法确认原文件夹，请核对保存位置"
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

    // Only a new, readable file explicitly supplied by the user may replace
    // an existing pin. A background listing or Select All must still use add.
    @discardableResult mutating func selectImport(_ url: URL, stamp: Core.FileStamp) -> Bool {
        let file = url.standardizedFileURL
        guard let old = stamps[file] else { return add(file, stamp: stamp) }
        guard !old.matchesIPA(stamp) else { return false }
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
            return stamps[file]?.matchesIPA(fact.stamp) != true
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

// Inspect the same metadata used by skipsHiddenFiles off the main actor.
// Recreate the URL to avoid Finder flags cached on an older item at this path.
func hiddenFromIPAListing(_ file: URL) -> Bool {
    if file.lastPathComponent.hasPrefix(".") { return true }
    let url = URL(fileURLWithPath: file.path)
    return (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) != false
}

// Preserve the order of separate drops even if the second resolves first.
struct IPAImportQueue {
    struct Batch {
        let requested: Int
        private(set) var items: [(URL, Core.FileStamp)]
        var deselected = 0
        var selectOnFinish = true
        var hidden: Set<URL> = []
        static func inspect(_ urls: [URL], requested: Int) -> Batch {
            var batch = Batch(requested: requested, items: [])
            for url in urls {
                let file = url.standardizedFileURL
                guard let stamp = IPAFileFact.readable(file).stamp else { continue }
                batch.items.append((file, stamp))
                if hiddenFromIPAListing(file) { batch.hidden.insert(file) }
            }
            return batch
        }
    }
    private var order: [UUID] = []
    private var ready: [UUID: Batch] = [:]
    private var excluded: [UUID: Set<URL>] = [:]
    private var libraryOnly = Set<UUID>()

    mutating func keepInLibraryOnly() {
        libraryOnly.formUnion(order)
    }

    // A later deselection takes precedence over earlier imports of that file.
    mutating func deselect(_ files: Set<URL>) {
        guard !files.isEmpty else { return }
        for ticket in order { excluded[ticket, default: []].formUnion(files) }
    }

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
            let skip = excluded.removeValue(forKey: next) ?? []
            let kept = item.items.filter { !skip.contains($0.0) }
            result.append(Batch(requested: item.requested, items: kept,
                                deselected: item.items.count - kept.count,
                                selectOnFinish: libraryOnly.remove(next) == nil, hidden: item.hidden))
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
    typealias Apply = ([URL: IPAFileFact], DownloadHistory.Maintenance) -> Void
    private var queued: (Set<URL>, [DownloadedIPA], Apply)?
    func refresh(_ paths: Set<URL>, downloads: [DownloadedIPA] = [], periodic: Bool = false,
                 apply: @escaping Apply = { _, _ in }) {
        if periodic && running { return }
        queued = (paths, downloads, apply)
        guard !running else { return }
        running = true
        Task {
            defer { running = false }
            while let (paths, downloads, apply) = queued {
                queued = nil
                var result = await reader(paths)
                guard queued == nil else { continue }
                // A sync client can briefly remove a file before replacing it.
                // Retry only missing downloads, and discard superseded scans.
                let candidates = downloads.filter { result[$0.url.standardizedFileURL] == .missing }
                var changes = DownloadHistory.Maintenance()
                if !candidates.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    guard queued == nil else { continue }
                    let confirmed = await Task.detached(priority: .utility) {
                        candidates.map { entry in (entry, entry.recheckAbsence()) }
                    }.value
                    guard queued == nil else { continue }
                    for (entry, fact) in confirmed {
                        result[entry.url.standardizedFileURL] = fact
                        if fact == .missing { changes.removed.insert(entry.identity) }
                    }
                }
                // Never infer the original folder for a missing legacy download.
                let legacy = downloads.filter {
                    $0.parent == nil && $0.verifiedStamp(in: result) != nil
                }
                if !legacy.isEmpty {
                    changes.parents = await Task.detached(priority: .utility) {
                        var parents = [DownloadedIPA.Identity: DownloadedIPA.DirectoryStamp]()
                        for entry in legacy {
                            if let parent = entry.verifiedParent() { parents[entry.identity] = parent }
                        }
                        return parents
                    }.value
                    guard queued == nil else { continue }
                }
                if result != facts { facts = result }
                apply(result, changes)
            }
        }
    }
}


/// Identify one choice, even if the user returns to the same account.
struct SetupIPARequest: Equatable {
    let account: UUID
    private let id = UUID()

    func isCurrent(_ pending: Self?, selected: UUID?) -> Bool {
        self == pending && account == selected
    }
}

struct DownloadedIPA: Codable, Identifiable, Equatable {
    let url: URL
    let appName: String
    var accountID: UUID?
    var appID: String?
    var version: String?
    var bundleID: String?
    var stamp: Core.FileStamp?
    var parent: DirectoryStamp?
    var id: String { url.standardizedFileURL.path }

    typealias DirectoryStamp = Core.DirectoryStamp

    init(url: URL, appName: String, accountID: UUID? = nil, appID: String? = nil,
         version: String? = nil, bundleID: String? = nil, stamp: Core.FileStamp? = nil) {
        self.url = url
        self.appName = appName
        self.accountID = accountID
        self.appID = appID
        self.version = version
        self.bundleID = bundleID
        self.stamp = stamp
        parent = verifiedParent()
    }

    fileprivate func verifiedParent() -> DirectoryStamp? {
        let directory = url.deletingLastPathComponent()
        guard let stamp, let parent = DirectoryStamp(directory), parent.device == stamp.device,
              stamp.matchesIPA(IPAFileFact.read(url).stamp),
              DirectoryStamp(directory) == parent else { return nil }
        return parent
    }

    struct Identity: Hashable {
        let path: String
        let stamp: Core.FileStamp?
        let parent: DirectoryStamp?
    }
    var identity: Identity { Identity(path: id, stamp: stamp, parent: parent) }

    // ENOENT can also mean an unmounted disk or a missing parent. Check the
    // directory on the original device before trusting a second negative lookup.
    fileprivate func recheckAbsence() -> IPAFileFact {
        let file = url.standardizedFileURL
        let directory = file.deletingLastPathComponent()
        guard let parent, parent.device == stamp?.device, DirectoryStamp(directory) == parent else {
            return .unverifiedFolder
        }
        guard access(directory.path, R_OK | X_OK) == 0 else { return .unavailable }
        let fact = IPAFileFact.read(file)
        guard fact == .missing else { return fact }
        guard DirectoryStamp(directory) == parent else { return .unverifiedFolder }
        return .missing
    }

    // Only ignore ctime drift when both content generations are available.
    // In particular, never promote a changed legacy record to a fresh stamp.
    func matchesDownload(_ current: Core.FileStamp) -> Bool {
        stamp?.matchesIPA(current) == true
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
        // Leave room for extensions and disambiguating numbers on the destination volume.
        func clipped(_ value: String, bytes: Int) -> String {
            var result = ""
            for character in value {
                if result.utf8.count + character.utf8.count > bytes { break }
                result.append(character)
            }
            return result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let suffix = version.map { clipped(cleaned($0), bytes: 80) }.flatMap { $0.isEmpty ? nil : "_" + $0 } ?? ""
        let stem = clipped(cleaned(appName), bytes: 216 - suffix.utf8.count)
        return (stem.isEmpty ? "应用" : stem) + suffix + (noUpdate ? "_no-update.ipa" : ".ipa")
    }

    // Keep the original target and its pinned directory/overwrite checks if the new filename cannot be resolved.
    static func finalTarget(initial: Core.OutputTarget, suggestedName: String?) -> Core.OutputTarget {
        finalTarget(initial: initial, suggestedName: suggestedName) { name, directory in
            try unusedTarget(named: name, in: directory, pinnedParent: initial.parent)
        }
    }

    static func finalTarget(initial: Core.OutputTarget, suggestedName: String?,
                            resolve: (String, URL) throws -> Core.OutputTarget) -> Core.OutputTarget {
        guard let name = suggestedName else { return initial }
        guard let candidate = try? resolve(name, initial.url.deletingLastPathComponent()),
              candidate.parent == initial.parent else {
            return initial
        }
        return candidate
    }

    static func unusedTarget(named filename: String, in directory: URL,
                             pinnedParent: Core.DirectoryStamp? = nil) throws -> Core.OutputTarget {
        let name = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var number = 1
        while true {
            let suffix = number == 1 ? "" : "-\(number)"
            let candidate = directory.appendingPathComponent(name + suffix).appendingPathExtension(ext)
            let target = try Core.OutputTarget(candidate, pinnedParent: pinnedParent)
            if target.original == nil { return target }
            number += 1
        }
    }
}

struct DownloadHistory {
    init() {}
    static let key = "savedIPADownloads"
    private(set) var entries: [DownloadedIPA] = []
    private(set) var unreadable = false
    private(set) var skipped = 0

    private struct Row: Decodable {
        let value: DownloadedIPA?
        init(from decoder: Decoder) throws { value = try? DownloadedIPA(from: decoder) }
    }

    init(defaults: UserDefaults) {
        guard let raw = defaults.object(forKey: Self.key) else { return }
        guard let data = raw as? Data, let rows = try? JSONDecoder().decode([Row].self, from: data) else {
            unreadable = true
            return
        }
        var seen = Set<String>()
        for row in rows {
            guard let item = row.value, item.url.isFileURL else { skipped += 1; continue }
            if seen.insert(item.id).inserted { entries.append(item) }
        }
        unreadable = skipped > 0 && entries.isEmpty
    }

    struct Maintenance {
        var removed = Set<DownloadedIPA.Identity>()
        var parents: [DownloadedIPA.Identity: DownloadedIPA.DirectoryStamp] = [:]
        var isEmpty: Bool { removed.isEmpty && parents.isEmpty }

        func apply(to entries: inout [DownloadedIPA]) {
            entries.removeAll { removed.contains($0.identity) }
            for index in entries.indices {
                if let parent = parents[entries[index].identity] { entries[index].parent = parent }
            }
        }
    }
}
