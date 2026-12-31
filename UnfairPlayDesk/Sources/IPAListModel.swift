import Foundation

// A file's name, icon and status must come from the same version as its selection stamp.
struct IPAListFile {
    let entry: IPAStatusEntry?
    let stamp: Core.FileStamp?

    init?(_ file: URL, term: String, cached: IPAStatusEntry?, observed: IPAFileFact?) {
        let entry = cached.flatMap { observed == nil || $0.matchesPinned(observed?.stamp) ? $0 : nil }
        guard term.isEmpty || [file.lastPathComponent, entry?.metadata.name, entry?.metadata.bundleID].contains(where: {
            $0?.localizedCaseInsensitiveContains(term) == true
        }) else { return nil }
        self.entry = entry
        stamp = observed?.stamp ?? entry?.stamp
    }
}

enum IPAListFilter: String, CaseIterable {
    case all = "全部"
    case encrypted = "未解密"
    case permasigned = "已永签"
    case clear = "已解密"
    case unknown = "待确认"

    var help: String {
        switch self {
        case .all: "显示搜索范围内的全部文件，包括读取中和状态未确认的 IPA"
        case .encrypted: "未识别为永签格式的加密 IPA"
        case .permasigned: "已识别为 a775 或 c1f2 格式的 IPA"
        case .clear: "已解密或没有加密标记的 IPA"
        case .unknown: "正在读取、读取失败或状态尚未确认的 IPA"
        }
    }
}

enum IPAListCategory: CaseIterable {
    case encrypted, permasigned, clear, unknown

    init(_ metadata: IPAMetadata?) {
        switch metadata?.status {
        case .encrypted: self = metadata?.isPermasignPersonalized == true ? .permasigned : .encrypted
        case .clear: self = .clear
        case .unknown, nil: self = .unknown
        }
    }

    var filter: IPAListFilter {
        switch self {
        case .encrypted: .encrypted
        case .permasigned: .permasigned
        case .clear: .clear
        case .unknown: .unknown
        }
    }

    var title: String { filter.rawValue }
}

struct IPAListResults {
    struct Row: Identifiable {
        let id: URL
        let file: IPAListFile
        let category: IPAListCategory
    }

    private(set) var counts: [IPAListFilter: Int] = [:]
    private(set) var rows: [Row] = []
    private(set) var groups: [IPAListCategory: [Row]] = [:]
    private(set) var visible: Set<URL> = []
    private(set) var selectable: [Row] = []

    init(files: [URL], statuses: [URL: IPAStatusEntry], observed: [URL: IPAFileFact],
         query: String, filter: IPAListFilter, grouped: Bool, collapsed: Set<IPAListCategory>) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        for url in files {
            guard let file = IPAListFile(url, term: term, cached: statuses[url], observed: observed[url]) else { continue }
            let category = IPAListCategory(file.entry?.metadata)
            counts[.all, default: 0] += 1
            counts[category.filter, default: 0] += 1
            guard filter == .all || category.filter == filter else { continue }
            let row = Row(id: url, file: file, category: category)
            rows.append(row)
            if grouped {
                groups[category, default: []].append(row)
                if collapsed.contains(category) { continue }
            }
            visible.insert(url)
            if file.stamp != nil { selectable.append(row) }
        }
    }

    // Selecting the current results must neither drop choices in other filters
    // nor replace an earlier choice with a different file at the same path.
    static func select(_ rows: [Row], into selection: inout IPASelection) {
        for row in rows {
            if let stamp = row.file.stamp { selection.add(row.id, stamp: stamp) }
        }
    }

    func hidden(in selection: IPASelection) -> [URL] {
        selection.files.filter { !visible.contains($0) }
    }

    func allSelected(in selection: IPASelection) -> Bool {
        !selectable.isEmpty && selectable.allSatisfy { selection.stamps[$0.id] != nil }
    }

    func toggleAll(in selection: inout IPASelection) {
        if allSelected(in: selection) { selection.remove(Set(selectable.map(\.id))) }
        else { Self.select(selectable, into: &selection) }
    }
}
