import SwiftUI
import AppKit

enum IPASortOrder: String, CaseIterable {
    case recent = "recent"
    case name = "name"
    case size = "size"

    var label: String {
        switch self {
        case .recent: "按最近修改"
        case .name: "按应用名称"
        case .size: "按文件大小"
        }
    }

    func sort(_ files: [URL], statuses: [URL: IPAStatusEntry], observed: [URL: IPAFileFact]) -> [URL] {
        files.sorted { a, b in
            switch self {
            case .recent:
                let sa = statuses[a]?.stamp ?? observed[a]?.stamp
                let sb = statuses[b]?.stamp ?? observed[b]?.stamp
                let ta = (sa?.modifiedSeconds ?? 0, sa?.modifiedNanos ?? 0)
                let tb = (sb?.modifiedSeconds ?? 0, sb?.modifiedNanos ?? 0)
                if ta != tb { return ta > tb }
                return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
            case .name:
                let na = statuses[a]?.metadata.name ?? a.deletingPathExtension().lastPathComponent
                let nb = statuses[b]?.metadata.name ?? b.deletingPathExtension().lastPathComponent
                let cmp = na.localizedStandardCompare(nb)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
            case .size:
                let za = statuses[a]?.metadata.bytes ?? statuses[a]?.stamp.size ?? observed[a]?.stamp?.size ?? 0
                let zb = statuses[b]?.metadata.bytes ?? statuses[b]?.stamp.size ?? observed[b]?.stamp?.size ?? 0
                if za != zb { return za > zb }
                return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
            }
        }
    }
}

private enum IPAListCategory: String, CaseIterable, Hashable {
    case encrypted, c1f2, clear, unknown

    var title: String {
        switch self {
        case .encrypted: "未解密"
        case .c1f2: "已永签 (c1f2)"
        case .clear: "已解密 / 无加密标记"
        case .unknown: "状态未确认"
        }
    }

    static func classify(_ entry: IPAStatusEntry?) -> Self {
        guard let entry else { return .unknown }
        switch entry.status {
        case .encrypted:
            return entry.metadata.isC1F2Personalized ? .c1f2 : .encrypted
        case .clear:
            return .clear
        case .unknown:
            return .unknown
        }
    }
}

private enum IPAListFilter: String, CaseIterable {
    case all = "全部"
    case encrypted = "未解密"
    case c1f2 = "已永签"
    case clear = "已解密"

    func includes(_ category: IPAListCategory) -> Bool {
        switch self {
        case .all: true
        case .encrypted: category == .encrypted
        case .c1f2: category == .c1f2
        case .clear: category == .clear
        }
    }
}

struct IPAFolderList: View {
    let folder: URL
    let revision: Int
    @Binding var chosen: IPASelection
    @Binding var imports: IPAImportQueue
    let changedSelection: () -> Void
    private var selection: [URL] { chosen.files }
    @ViewState private var observedFiles: [URL: IPAFileFact] = [:]
    @ViewState private var retryUnknown = false
    let additionalFiles: [URL]
    @Binding var statuses: [URL: IPAStatusEntry]
    let profiles: [Profile]
    let selectedAccount: UUID?
    let modelSelectors: [UUID: Set<String>]
    let modelCheckStates: [UUID: ModelCheckState]
    let downloads: [DownloadedIPA]
    let canSwitchAccount: Bool
    let switchAccount: (UUID) -> Void
    let viewReport: (URL) -> Void
    let sendToDevice: (URL) -> Void
    let trashSingle: (URL, Core.FileStamp?) -> Void
    let changeFolder: () -> Void
    let browse: () -> Void
    @ViewState private var listing: Listing?
    @ViewState private var retry = 0
    @ViewState private var slowRead = false
    @ViewState private var query = ""
    @ViewState private var filter: IPAListFilter = .all
    @ViewState private var collapsed: Set<IPAListCategory> = []
    @AppStorage("ipaListSortOrder") private var sortOrderRaw = IPASortOrder.recent.rawValue
    @AppStorage("compactIPAListRows") private var compactRows = false
    @ObservedObject private var theme = DeskTheme.shared

    private var sortOrder: IPASortOrder {
        IPASortOrder(rawValue: sortOrderRaw) ?? .recent
    }

    private struct Listing { let folder: URL; let result: Result<[URL], Error> }

    var body: some View {
        let scan = IPAFolderScan(folder: folder, revision: revision &+ retry, additionalFiles: additionalFiles, selection: selection)
        let current = listing?.folder == folder ? listing?.result : nil
        let listedFiles = (try? current?.get()) ?? []
        var directoryFiles = Set(listedFiles)
        let selectedFiles = Set(selection.map(\.standardizedFileURL))
        let external = (additionalFiles + selection).map(\.standardizedFileURL).filter { directoryFiles.insert($0).inserted }
        let externalFiles = Set(external)
        let files = sortOrder.sort(listedFiles + external, statuses: statuses, observed: observedFiles)
        let visible = files.filter { matches($0) && filter.includes(IPAListCategory.classify(statuses[$0])) }
        let groups = Dictionary(grouping: visible) { IPAListCategory.classify(statuses[$0]) }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "folder").font(.system(size: 14)).foregroundStyle(DeskAppearance.accent)
                Text("默认文件夹").font(.system(size: 12, weight: .semibold))
                Text(folder.path).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(folder.path)
                Spacer(minLength: 8)
                Button("更改…", action: changeFolder).controlSize(.small)
                if !files.isEmpty {
                    Button("添加 IPA…", action: browse).controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if current == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(slowRead ? "等待系统打开文件夹，请检查访问提示或点「更改…」重新选择。" : "正在读取默认文件夹…")
                }.font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 10)
                    .task(id: scan) {
                        slowRead = false
                        do { try await Task.sleep(for: .seconds(4)) } catch { return }
                        guard !Task.isCancelled else { return }
                        slowRead = true
                        await scan.updateStatuses(for: external, cache: { statuses }, apply: { statuses = $0 })
                    }
            } else if case .some(.failure(let error)) = current {
                HStack(spacing: 8) {
                    Label("无法读取默认文件夹", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error.localizedDescription).lineLimit(2).help(error.localizedDescription)
                    Button("重试", action: retryListing).buttonStyle(.link)
                }.font(.system(size: 12)).padding(.horizontal, 14).padding(.bottom, 10)
            }

            if !files.isEmpty {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索应用名、Bundle ID 或文件名", text: $query).textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain).help("清除筛选")
                        }
                    }
                    .font(.system(size: 11))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 8))

                    Picker("文件状态", selection: $filter) {
                        ForEach(IPAListFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 244)

                    Menu {
                        Picker("排序方式", selection: $sortOrderRaw) {
                            ForEach(IPASortOrder.allCases, id: \.rawValue) { order in
                                Text(order.label).tag(order.rawValue)
                            }
                        }.pickerStyle(.inline)
                    } label: {
                        Image(systemName: "arrow.up.arrow.down").font(.system(size: 12)).frame(width: 24, height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("排序：\(sortOrder.label)")

                    Button {
                        compactRows.toggle()
                    } label: {
                        Image(systemName: compactRows ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                            .font(.system(size: 12))
                            .frame(width: 24, height: 24)
                            .foregroundStyle(compactRows ? DeskAppearance.accent : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help(compactRows ? "切换为标准两行视图" : "切换为超紧凑单行视图")
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            Divider()

            Group {
                if !visible.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(IPAListCategory.allCases, id: \.self) { category in
                                if let group = groups[category] {
                                    fileSection(group, category: category, selected: selectedFiles, external: externalFiles)
                                }
                            }
                        }.padding(8)
                    }
                } else if !files.isEmpty {
                    DeskEmptyState(symbol: "magnifyingglass", title: "没有匹配的 IPA", message: "调整搜索关键词或上方状态筛选。")
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "square.and.arrow.down").font(.system(size: 28, weight: .light))
                            .foregroundStyle(DeskAppearance.accent).frame(width: 60, height: 60)
                            .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 17))
                        Text("将 IPA 拖到这里").font(.system(size: 16, weight: .semibold))
                        Button("添加 IPA…", action: browse).buttonStyle(DeskPrimaryButtonStyle(compact: true))
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(RoundedRectangle(cornerRadius: 12).strokeBorder(DeskAppearance.accent.opacity(0.25),
                            style: StrokeStyle(lineWidth: 1, dash: [6, 5]))).padding(18)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)

            if !files.isEmpty {
                Divider()
                HStack(spacing: 10) {
                    Text("共 \(files.count) 份 IPA").font(.system(size: 11)).foregroundStyle(.secondary)
                    if visible.count != files.count {
                        Text("· 显示 \(visible.count) 份").font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("重置筛选") { query = ""; filter = .all }.buttonStyle(.link).font(.system(size: 11))
                    }
                    Spacer()
                    if !selection.isEmpty {
                        let hidden = selectedFiles.subtracting(Set(visible)).count
                        Text("已选 \(selection.count) 份").font(.system(size: 11, weight: .semibold)).foregroundStyle(DeskAppearance.accent)
                        if hidden > 0 { Text("（含 \(hidden) 份未显示）").font(.system(size: 11)).foregroundStyle(.orange) }
                        Button("取消选择") { chosen = IPASelection(); imports = IPAImportQueue() }.buttonStyle(.borderless).controlSize(.small)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
        .deskCard()
        .contentShape(Rectangle())
        .task(id: scan) {
            let initial = chosen
            await scan.run(cache: { statuses },
                           listed: { listing = Listing(folder: folder, result: $0) },
                           apply: { statuses = $0 }, retryUnknown: retryUnknown,
                           observed: { facts in
                               observedFiles = facts
                               if initial == chosen, chosen.discardChanged(facts) { changedSelection() }
                           })
            if !Task.isCancelled { retryUnknown = false }
        }
    }

    private func retryListing() {
        slowRead = false
        listing = nil
        retry &+= 1
    }

    private func matches(_ file: URL) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return true }
        let metadata = statuses[file]?.metadata
        return [file.lastPathComponent, metadata?.name ?? "", metadata?.bundleID ?? ""].contains { $0.localizedCaseInsensitiveContains(term) }
    }

    private func modelHint(_ file: URL) -> IPAModelHint? {
        guard let entry = statuses[file] else { return nil }
        return IPAModelHint.resolve(entry.metadata, profiles: profiles, selected: selectedAccount,
                                    selectors: modelSelectors, states: modelCheckStates)
    }

    private func origin(_ file: URL) -> String? {
        guard let entry = statuses[file],
              let source = downloads.first(where: { $0.url.standardizedFileURL == file && $0.matchesDownload(entry.stamp) }),
              let id = source.accountID else { return nil }
        return "下载档案 · " + (profiles.first { $0.id == id }?.name ?? "已删除档案")
    }

    private func toggleCollapse(_ category: IPAListCategory) {
        if collapsed.contains(category) {
            collapsed.remove(category)
        } else {
            collapsed.insert(category)
        }
    }

    private func fileSection(_ files: [URL], category: IPAListCategory, selected: Set<URL>, external: Set<URL>) -> some View {
        let isCollapsed = collapsed.contains(category)
        let selectedInGroup = files.filter { selected.contains($0) }.count
        return LazyVStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    toggleCollapse(category)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        Text(category.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        Text("\(files.count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                        if isCollapsed && selectedInGroup > 0 {
                            Text("已选 \(selectedInGroup)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(DeskAppearance.accent)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)

                Spacer()

                if category == .unknown {
                    Button("重新读取") { retryUnknown = true; retryListing() }.buttonStyle(.borderless).controlSize(.small)
                } else if category == .encrypted || category == .c1f2 {
                    Button(category == .c1f2 ? "全选已永签" : "全选未解密") {
                        var next = chosen
                        for file in files where !selected.contains(file) {
                            if let stamp = statuses[file]?.stamp { next.add(file, stamp: stamp) }
                        }
                        chosen = next
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(files.allSatisfy { selected.contains($0) })
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            if !isCollapsed {
                ForEach(files, id: \.self) { file in
                    HStack(spacing: 4) {
                        let pending = statuses[file] == nil && observedFiles[file] == nil && !selected.contains(file)
                        Button { toggle(file) } label: {
                            fileRow(file, category: category, selected: selected.contains(file), external: external.contains(file))
                        }
                        .buttonStyle(.plain)
                        .deskHover()
                        .accessibilityAddTraits(selected.contains(file) ? .isSelected : [])
                        .disabled(pending)

                        if pending {
                            Text("核对中…").font(.caption).foregroundStyle(.secondary).padding(.trailing, 8)
                        }
                        if let account = modelHint(file)?.account {
                            Button("切换") { switchAccount(account) }
                                .controlSize(.mini)
                                .disabled(!canSwitchAccount)
                                .padding(.trailing, 8)
                        }
                    }
                    .background(selected.contains(file) ? DeskAppearance.accent.opacity(0.09) : .clear,
                                in: RoundedRectangle(cornerRadius: 7))
                    .contextMenu {
                        let rowStamp = statuses[file]?.stamp ?? observedFiles[file]?.stamp ?? chosen.stamps[file]
                        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        Button("永久签名 / 安装到设备…") { sendToDevice(file) }
                            .disabled(rowStamp == nil)
                        Button("查看解密报告") { viewReport(file) }
                        Divider()
                        Button("移到废纸篓…", role: .destructive) { trashSingle(file, rowStamp) }
                            .disabled(rowStamp == nil)
                    }
                }
            }
        }
        .padding(6)
        .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 9))
    }

    private func toggle(_ file: URL) {
        if chosen.stamps[file] != nil {
            chosen.remove([file])
            imports = IPAImportQueue()
        } else if let stamp = statuses[file]?.stamp ?? observedFiles[file]?.stamp {
            chosen.add(file, stamp: stamp)
        } else {
            changedSelection()
            retryListing()
        }
    }

    private func rowTooltip(_ file: URL, metadata: IPAMetadata?) -> String {
        var lines = [file.path]
        if let bundle = metadata?.bundleID, !bundle.isEmpty { lines.append("Bundle ID: \(bundle)") }
        if let origin = origin(file) { lines.append(origin) }
        if let hint = modelHint(file) { lines.append(hint.text) }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func hintBadge(_ hint: IPAModelHint?, category: IPAListCategory) -> some View {
        if category == .c1f2 {
            Text("c1f2 永签")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DeskAppearance.accent)
                .padding(.horizontal, 6).padding(.vertical, 1.5)
                .background(DeskAppearance.accent.opacity(0.11), in: Capsule())
        } else if let hint {
            let matched = hint.text.contains("匹配")
            Text(hint.text)
                .font(.system(size: 10, weight: matched ? .medium : .regular))
                .foregroundStyle(matched ? DeskAppearance.accent : .secondary)
                .padding(.horizontal, 6).padding(.vertical, 1.5)
                .background((matched ? DeskAppearance.accent : Color.primary).opacity(matched ? 0.1 : 0.05), in: Capsule())
                .lineLimit(1)
        }
    }

    private func fileRow(_ file: URL, category: IPAListCategory, selected: Bool, external: Bool) -> some View {
        let entry = statuses[file]
        let metadata = entry?.metadata
        let hint = modelHint(file)
        let iconSize: CGFloat = compactRows ? 22 : 30
        let displayTitle = metadata?.name ?? file.deletingPathExtension().lastPathComponent
        let fileLabel = external ? file.path : file.lastPathComponent
        let secondaryParts = [
            metadata?.bundleID.flatMap { $0.isEmpty ? nil : $0 },
            origin(file),
            fileLabel
        ].compactMap { $0 }

        return HStack(spacing: 9) {
            Group {
                if let icon = entry?.icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "doc.zipper")
                        .font(.system(size: compactRows ? 14 : 19, weight: .light))
                        .foregroundStyle(DeskAppearance.accent)
                }
            }
            .frame(width: iconSize, height: iconSize)
            .clipShape(RoundedRectangle(cornerRadius: compactRows ? 5 : 7))

            if compactRows {
                HStack(spacing: 6) {
                    Text(displayTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if let version = metadata?.version, !version.isEmpty {
                        Text(version).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(file.lastPathComponent)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(displayTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        if let version = metadata?.version, !version.isEmpty {
                            Text(version).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        hintBadge(hint, category: category)
                    }
                    Text(secondaryParts.joined(separator: " · "))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            if compactRows {
                hintBadge(hint, category: category)
            }
            if let size = metadata?.bytes ?? entry?.stamp.size {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 13))
                .foregroundStyle(selected ? DeskAppearance.accent : Color.secondary.opacity(0.35))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, compactRows ? 5 : 6.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(rowTooltip(file, metadata: metadata))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
