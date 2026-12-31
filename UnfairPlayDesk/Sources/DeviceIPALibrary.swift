import Foundation

enum DeviceIPAFilter: String, CaseIterable {
    case all = "全部"
    case matched = "已匹配"
    case convertible = "可转换"
}

// Describes the file relative to the current target, independent of device authorization.
enum DeviceIPAState: Equatable {
    case matched(AirFairProvider)
    case cross(AirFairProvider, AirFairProvider)
    case model(String)
    case candidate(String)
    case checkingModel, missingModel, clear, unknown, reading, unreadable

    // Files without a confirmed match or conversion remain visible under All.
    var group: DeviceIPAFilter? {
        switch self {
        case .matched: .matched
        case .cross, .model: .convertible
        default: nil
        }
    }

    var canAttempt: Bool {
        switch self {
        case .matched, .cross, .model, .candidate: true
        default: false
        }
    }

    var needsVerification: Bool {
        if case .candidate = self { return true }
        return false
    }

    // An unindexed model can still be tried manually. Don't promise a match
    // based only on the selected account, an incomplete scan or the filename.
    static func classify(_ metadata: IPAMetadata, resolution: C1F2ModelResolution,
                         selectors: [UUID: Set<String>], checking: Bool) -> Self {
        if metadata.status == .clear { return .clear }
        switch resolution {
        case .alreadyTarget(let target): return .matched(target)
        case .builtinCrossConvert(let source, let target): return .cross(source, target)
        case .clearNotSupported: return .clear
        case .model(_, let id, let name):
            guard metadata.status == .encrypted else { return .unknown }
            guard metadata.selectorScanComplete == true, let ids = metadata.selectorIDs,
                  !ids.isEmpty, Set(ids).isSubset(of: selectors[id] ?? []) else {
                return checking ? .checkingModel : .candidate(name)
            }
            return .model(name)
        case .missingModel:
            guard metadata.status == .encrypted, metadata.selectorScanComplete == true,
                  metadata.selectorIDs?.isEmpty == false else { return .unknown }
            return checking ? .checkingModel : .missingModel
        }
    }
}

struct DeviceIPALibraryState: Equatable {
    var query = ""
    var filter: DeviceIPAFilter = .all
    // nil means normal, single-file installation mode.
    var batch: IPASelection?

    mutating func toggleBatch() {
        batch = batch == nil ? IPASelection() : nil
    }

    mutating func toggle(_ url: URL, stamp: Core.FileStamp) {
        guard batch != nil else { return }
        if batch?.stamps[url] != nil { batch?.remove([url]) }
        else { batch?.add(url, stamp: stamp) }
    }

    mutating func toggleAll(_ visible: IPASelection) {
        guard var selected = batch, !visible.files.isEmpty else { return }
        if visible.isContained(in: selected) {
            selected.remove(Set(visible.files))
        } else {
            for file in visible.files {
                if let stamp = visible.stamps[file] { selected.add(file, stamp: stamp) }
            }
        }
        batch = selected
    }

    // Never promote a replacement at the same path into an existing selection.
    mutating func restrictBatch(to available: IPASelection) {
        guard let selected = batch else { return }
        let removed = Set(selected.files.filter { file in
            selected.stamps[file]?.matchesIPA(available.stamps[file]) != true
        })
        if !removed.isEmpty { batch?.remove(removed) }
    }
}

struct DeviceIPAResults {
    struct Row: Identifiable {
        let id: URL
        let entry: IPAStatusEntry?
        let stamp: Core.FileStamp?
        let state: DeviceIPAState
    }

    private(set) var counts: [DeviceIPAFilter: Int] = [:]
    private(set) var rows: [Row] = []
    // Keep identity checks independent of filters. Only visible rows are actionable.
    private(set) var allAvailable = IPASelection()
    private(set) var available = IPASelection()

    // A missing or replaced file is handled by restrictBatch. Calling it
    // hidden first would dismiss the request with the wrong explanation.
    func hidesSelection(_ batch: IPASelection?) -> Bool {
        guard let batch, !batch.isContained(in: available) else { return false }
        return batch.isContained(in: allAvailable)
    }

    func includes(_ selection: DeviceIPASelection?) -> Bool {
        guard let selection else { return true }
        let url = selection.url.standardizedFileURL
        return rows.contains { $0.id == url }
    }

    init(files: [URL], statuses: [URL: IPAStatusEntry], observed: [URL: IPAFileFact],
         finished: Bool, library: DeviceIPALibraryState, classify: (IPAMetadata) -> DeviceIPAState) {
        let term = library.query.trimmingCharacters(in: .whitespacesAndNewlines)
        for file in files {
            if library.batch != nil, let stamp = IPAListFile(file, term: "", cached: statuses[file], observed: observed[file])?.stamp {
                allAvailable.add(file, stamp: stamp)
            }
            guard let item = IPAListFile(file, term: term, cached: statuses[file], observed: observed[file]) else { continue }
            let state = item.entry.map { classify($0.metadata) } ?? (finished ? .unreadable : .reading)
            counts[.all, default: 0] += 1
            let group = state.group
            if let group { counts[group, default: 0] += 1 }
            guard library.filter == .all || group == library.filter else { continue }
            rows.append(Row(id: file, entry: item.entry, stamp: item.stamp, state: state))
            if library.batch != nil, let stamp = item.stamp { available.add(file, stamp: stamp) }
        }
    }
}

extension IPASelection {
    func isContained(in available: IPASelection) -> Bool {
        files.allSatisfy { stamps[$0]?.matchesIPA(available.stamps[$0]) == true }
    }
}

enum TrashSelection: Equatable {
    case decrypt(IPASelection)
    case device(IPASelection)

    var snapshot: IPASelection {
        switch self {
        case .decrypt(let selection), .device(let selection): selection
        }
    }
}
