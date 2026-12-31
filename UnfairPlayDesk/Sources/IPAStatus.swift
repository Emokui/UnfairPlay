import Foundation
import os
import AppKit
import ImageIO

enum IPAEncryptionStatus: String, Decodable, CaseIterable {
    case encrypted, clear, unknown

    var title: String {
        switch self {
        case .encrypted: "未解密"
        case .clear: "已解密 / 无加密标记"
        case .unknown: "状态未确认"
        }
    }
}

struct IPAMetadata: Decodable {
    static let c1f2SelectorID = "e3cfae50:00000002"
    static let a775SelectorID = "a775eea7:00000005"
    var path: String
    let status: IPAEncryptionStatus
    let name: String?
    let bundleID: String?
    let version: String?
    let build: String?
    let bytes: Int64?
    var icon: Data?
    let selectorIDs: [String]?
    let selectorScanComplete: Bool?
    var isC1F2Personalized: Bool {
        status != .clear && selectorScanComplete == true && Set(selectorIDs ?? []) == [Self.c1f2SelectorID]
    }
    var isA775Personalized: Bool {
        status != .clear && selectorScanComplete == true && Set(selectorIDs ?? []) == [Self.a775SelectorID]
    }
    var isPermasignPersonalized: Bool {
        isA775Personalized || isC1F2Personalized
    }
    var permasignProfileTag: String? {
        if isA775Personalized { return "a775" }
        if isC1F2Personalized { return "c1f2" }
        return nil
    }
    enum CodingKeys: String, CodingKey {
        case path, status, name, version, build, bytes, icon
        case bundleID = "bundle_id", selectorIDs = "selector_ids", selectorScanComplete = "selector_scan_complete"
    }
}

// A path can be reused between scans. An action may only consume metadata
// for the exact file version the user selected.
extension Dictionary where Key == URL, Value == IPAStatusEntry {
    func pinnedEntry(for file: URL, stamp: Core.FileStamp?) -> IPAStatusEntry? {
        guard let entry = self[file.standardizedFileURL], entry.matchesPinned(stamp) else { return nil }
        return entry
    }
}

struct IPAStatusEntry {
    let stamp: Core.FileStamp
    let metadata: IPAMetadata
    let icon: NSImage?
    var status: IPAEncryptionStatus { metadata.status }

    func downloadOrigin(for file: URL, downloads: [DownloadedIPA], profiles: [Profile]) -> String? {
        guard let source = downloads.first(where: { $0.url.standardizedFileURL == file && $0.matchesDownload(stamp) }),
              let id = source.accountID else { return nil }
        return "下载档案 · " + (profiles.first { $0.id == id }?.name ?? "已删除档案")
    }

    func saved(at url: URL, stamp: Core.FileStamp) -> Self {
        var metadata = metadata
        metadata.path = url.path
        return Self(stamp: stamp, metadata: metadata, icon: icon)
    }

    func matchesPinned(_ expected: Core.FileStamp?) -> Bool {
        guard let expected else { return false }
        return stamp.matchesIPA(expected)
    }
}

struct IPAModelHint {
    enum Match { case unconfirmed, matched, missing, partial }
    let text: String
    var account: UUID?
    var match: Match = .unconfirmed

    static func resolve(_ metadata: IPAMetadata, profiles: [Profile], selected: UUID?,
                        selectors: [UUID: Set<String>], states: [UUID: ModelCheckState]) -> Self? {
        guard metadata.status != .clear else { return nil }
        let required = Set(metadata.selectorIDs ?? [])
        guard metadata.selectorScanComplete == true, !required.isEmpty else {
            return Self(text: "许可信息未确认")
        }
        if metadata.isA775Personalized {
            return Self(text: "i4 永久签名 (a775)")
        }
        if metadata.isC1F2Personalized {
            return Self(text: "3u 永久签名 (c1f2)")
        }
        let active = profiles.filter { !$0.isDeletingInProgress }
        let candidates = active.filter { states[$0.id] == .valid && required.isSubset(of: selectors[$0.id] ?? []) }
        if let profile = candidates.first(where: { $0.id == selected }) ?? candidates.first {
            return Self(text: profile.id == selected ? "当前档案模型匹配" : "匹配模型 · \(profile.name)",
                        account: profile.id == selected ? nil : profile.id, match: .matched)
        }
        if active.contains(where: { states[$0.id] == nil || states[$0.id] == .checking }) {
            return Self(text: "正在校验模型…")
        }
        if active.contains(where: { states[$0.id] == .valid && (selectors[$0.id] ?? []).isEmpty }) {
            return Self(text: "模型关联待确认")
        }
        let partial = active.contains { !(selectors[$0.id] ?? []).isDisjoint(with: required) }
        return Self(text: partial ? "部分许可匹配" : "尚未找到匹配模型", match: partial ? .partial : .missing)
    }
}

enum IPAStatusScanner {
    private final class ScanProcess: Sendable {
        private struct State: Sendable {
            var running: Process?
            var cancelled = false
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func start(_ process: Process) throws -> Bool {
            try state.withLock {
                guard !$0.cancelled else { return false }
                try process.run()
                $0.running = process
                return true
            }
        }

        func finished() {
            state.withLock { $0.running = nil }
        }

        func cancel() {
            state.withLock {
                $0.cancelled = true
                if let running = $0.running, running.isRunning { running.terminate() }
            }
        }
    }

    static func read(_ files: [URL], cached: [URL: IPAStatusEntry]) async -> [URL: IPAStatusEntry] {
        #if DESK_NATIVE_TRASH
        return [:]
        #else
        guard !files.isEmpty else { return [:] }
        guard (try? await Core.bundleVerification.value) != nil,
              let tools = Bundle.main.resourceURL?.appendingPathComponent("Tools") else { return [:] }
        let scan = ScanProcess()
        let work = Task.detached(priority: .utility) {
            var result: [URL: IPAStatusEntry] = [:]
            var pending: [(URL, Core.FileStamp)] = []
            for file in files {
                if Task.isCancelled { return result }
                guard let stamp = try? Core.fileStamp(file.resolvingSymlinksInPath()) else { continue }
                if let entry = cached[file], entry.stamp.matchesIPA(stamp) {
                    result[file] = entry.saved(at: file, stamp: stamp)
                } else {
                    pending.append((file, stamp))
                }
            }

            for start in stride(from: 0, to: pending.count, by: 24) {
                if Task.isCancelled { break }
                let items = pending[start..<min(start + 24, pending.count)]
                let paths = items.map { $0.0.path }
                let responses = inspect(paths, tools: tools, scan: scan)
                for (file, initial) in items {
                    guard let stamp = try? Core.fileStamp(file.resolvingSymlinksInPath()), initial.matchesIPA(stamp) else { continue }
                    if var metadata = responses[file.path] {
                        let icon = metadata.icon.flatMap(thumbnail)
                        metadata.icon = nil
                        result[file] = IPAStatusEntry(stamp: stamp, metadata: metadata, icon: icon)
                    }
                }
            }
            return result
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
            scan.cancel()
        }
        #endif
    }

    private static func thumbnail(_ data: Data) -> NSImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 80,
                                       kCGImageSourceShouldCacheImmediately: true]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: 36, height: 36))
    }

    private static func inspect(_ paths: [String], tools: URL, scan: ScanProcess) -> [String: IPAMetadata] {
        let process = Process()
        process.executableURL = tools.appendingPathComponent("worker")
        process.arguments = ["--parent", String(ProcessInfo.processInfo.processIdentifier),
                             tools.appendingPathComponent("unfairplay").path, "ipa-status", "--metadata", "--"] + paths
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? scan.start(process)) == true else { return [:] }
        defer { scan.finished() }
        let response = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let items = try? JSONDecoder().decode([IPAMetadata].self, from: response) else { return [:] }
        return Dictionary(items.map { ($0.path, $0) }, uniquingKeysWith: { _, item in item })
    }
}
