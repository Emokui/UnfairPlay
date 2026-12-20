import Foundation

struct IPAFolderScan: Equatable {
    let folder: URL
    let revision: Int
    let externalFiles: [URL]

    init(folder: URL, revision: Int, additionalFiles: [URL], selection: [URL]) {
        let directory = folder.standardizedFileURL
        self.folder = directory
        self.revision = revision
        let outsideSelection = selection.map(\.standardizedFileURL).filter { $0.deletingLastPathComponent() != directory }
        externalFiles = Array(Set(additionalFiles.map(\.standardizedFileURL) + outsideSelection)).sorted { $0.path < $1.path }
    }

    // Changing selection or reactivating the app can restart the view task while
    // macOS is still opening the same directory. Share only the in-flight read.
    @MainActor private static var pending: [URL: Task<Result<[URL], Error>, Never>] = [:]

    @MainActor private static func list(_ directory: URL) async -> Result<[URL], Error> {
        if let existing = pending[directory] { return await existing.value }
        let request = Task.detached(priority: .userInitiated) {
            Result { try Self.files(in: directory) }
        }
        pending[directory] = request
        defer { pending[directory] = nil }
        return await request.value
    }

    @MainActor func run(cache: () -> [URL: IPAStatusEntry],
                        listed: (Result<[URL], Error>) -> Void,
                        apply: ([URL: IPAStatusEntry]) -> Void,
                        retryUnknown: Bool = false,
                        observed: ([URL: IPAFileFact]) -> Void = { _ in },
                        read: ([URL], [URL: IPAStatusEntry]) async -> [URL: IPAStatusEntry] = IPAStatusScanner.read) async {
        let original = cache()
        let listing = await Self.list(folder)
        guard !Task.isCancelled else { return }
        listed(listing)
        var files = (try? listing.get()) ?? []
        var known = Set(files)
        files.append(contentsOf: externalFiles.filter { known.insert($0).inserted })
        if case .success = listing {
            // Keep concurrent additions and never prune on a failed directory read.
            var current = cache()
            let old = current.count
            for (path, entry) in original where !known.contains(path) && current[path]?.stamp == entry.stamp {
                current[path] = nil
            }
            if current.count != old { apply(current) }
        }
        await updateStatuses(for: files, cache: cache, apply: apply, retryUnknown: retryUnknown,
                             observed: observed, read: read)
    }

    @MainActor func updateStatuses(for files: [URL], cache: () -> [URL: IPAStatusEntry],
                                   apply: ([URL: IPAStatusEntry]) -> Void,
                                   retryUnknown: Bool = false,
                                   observed: ([URL: IPAFileFact]) -> Void = { _ in },
                                   read: ([URL], [URL: IPAStatusEntry]) async -> [URL: IPAStatusEntry] = IPAStatusScanner.read) async {
        guard !Task.isCancelled, !files.isEmpty else { return }
        // A failed inspection may return no entry. Drop obsolete metadata even
        // in that case, without overwriting a more recent scan or download.
        let before = cache()
        let facts = await Task.detached(priority: .utility) {
            Dictionary(files.map { ($0, IPAFileFact.read($0)) }, uniquingKeysWith: { first, _ in first })
        }.value
        guard !Task.isCancelled else { return }
        observed(facts)
        var baseline = cache()
        let oldCount = baseline.count
        for file in files where baseline[file]?.stamp == before[file]?.stamp {
            if baseline[file]?.stamp.matchesIPA(facts[file]?.stamp) != true { baseline[file] = nil }
        }
        if baseline.count != oldCount { apply(baseline) }
        var reusable = baseline
        if retryUnknown {
            for file in files where reusable[file]?.status == .unknown { reusable[file] = nil }
        }
        let scanned = await read(files, reusable)
        guard !Task.isCancelled else { return }
        let prior = baseline
        let (fresh, finalFacts) = await Task.detached(priority: .utility) {
            var latest = facts
            var verified: [URL: IPAStatusEntry] = [:]
            for file in files {
                let fact = IPAFileFact.read(file)
                latest[file] = fact
                guard let stamp = fact.stamp else { continue }
                // Partial responses may omit an unchanged file. Reuse only the
                // entry that still matches the on-disk file at merge time.
                if let next = scanned[file], next.stamp.matchesIPA(stamp) { verified[file] = next.saved(at: file, stamp: stamp) }
                else if let old = prior[file], old.stamp.matchesIPA(stamp) { verified[file] = old.saved(at: file, stamp: stamp) }
            }
            return (verified, latest)
        }.value
        guard !Task.isCancelled else { return }
        if finalFacts != facts { observed(finalFacts) }
        var current = cache()
        for file in files where current[file]?.stamp == baseline[file]?.stamp {
            current[file] = fresh[file]
        }
        apply(current)
    }

    private static func files(in directory: URL) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        return entries.filter {
            $0.pathExtension.lowercased() == "ipa" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.map(\.standardizedFileURL).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
