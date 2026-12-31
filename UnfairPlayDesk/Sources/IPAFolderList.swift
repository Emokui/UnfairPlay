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

struct IPAFolderList: View {
    let folder: URL
    let revision: Int
    @Binding var chosen: IPASelection
    @Binding var imports: IPAImportQueue
    @Binding var hasHiddenSelection: Bool
    @Binding var visibleFiles: Set<URL>?
    @Binding var cachedListing: Result<[URL], Error>?
    let changedSelection: () -> Void
    private var selection: [URL] { chosen.files }
    @ViewState private var observedFiles: [URL: IPAFileFact] = [:]
    @ViewState private var retryUnknown = false
    @ViewState private var scanFinished = false
    @AppStorage("groupIPAsByStatus") private var grouped = false
    let additionalFiles: [URL]
    let manual: ManualIPAEntries
    @Binding var statuses: [URL: IPAStatusEntry]
    let profiles: [Profile]
    let selectedAccount: UUID?
    let modelSelectors: [UUID: Set<String>]
    let modelCheckStates: [UUID: ModelCheckState]
    let downloads: [DownloadedIPA]
    let canSwitchAccount: Bool
    let switchAccount: (UUID) -> Void
    let viewReport: (URL, Core.FileStamp) -> Void
    let sendToDevice: (URL, Core.FileStamp) -> Void
    let canTrash: Bool
    let trashSingle: (URL, Core.FileStamp?) -> Void
    let changeFolder: () -> Void
    let browse: () -> Void
    @ViewState private var retry = 0
    @ViewState private var showPendingRead = false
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

    var body: some View {
        let scan = IPAFolderScan(folder: folder, revision: revision &+ retry, additionalFiles: additionalFiles, selection: selection)
        let current = cachedListing
        let listedFiles = (try? current?.get()) ?? []
        var directoryFiles = Set(listedFiles)
        let external = (additionalFiles + selection).map(\.standardizedFileURL).filter { directoryFiles.insert($0).inserted }
        let externalFiles = Set(external)
        let files = sortOrder.sort(listedFiles + external, statuses: statuses, observed: observedFiles)
        let results = IPAListResults(files: files, statuses: statuses, observed: observedFiles,
                                     query: query, filter: filter, grouped: grouped, collapsed: collapsed)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "folder").font(.system(size: 14)).foregroundStyle(DeskAppearance.accent)
                Text("IPA 库").font(.system(size: 12, weight: .semibold)).fixedSize()
                Text(folder.path).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(folder.path)
                Spacer(minLength: 8)
                Button("更改目录…", action: changeFolder).controlSize(.small)
                if !files.isEmpty {
                    Button("添加 IPA…", action: browse).controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if current == nil {
                Group {
                    if showPendingRead {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(slowRead ? "等待系统打开文件夹，请检查访问提示或点「更改目录…」重新选择。" : "正在读取默认文件夹…")
                        }.font(.system(size: 12)).foregroundStyle(.secondary)
                            .padding(.horizontal, 14).padding(.bottom, 10)
                    }
                }
                .task(id: scan) {
                    showPendingRead = false
                    slowRead = false
                    do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                    guard !Task.isCancelled else { return }
                    showPendingRead = true
                    do { try await Task.sleep(for: .milliseconds(3820)) } catch { return }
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

            if !files.isEmpty || !manual.files.isEmpty || filter != .all || !query.isEmpty {
                toolbar(results)
            }

            Divider()
            if !results.rows.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if grouped {
                            ForEach(IPAListCategory.allCases, id: \.self) { category in
                                if let rows = results.groups[category] {
                                    sectionHeader(category, rows: rows)
                                    if !collapsed.contains(category) {
                                        fileRows(rows, external: externalFiles)
                                    }
                                }
                            }
                        } else {
                            fileRows(results.rows, external: externalFiles)
                        }
                    }.padding(8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !files.isEmpty || filter != .all || !query.isEmpty {
                VStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").font(.system(size: 23, weight: .light))
                        .foregroundStyle(DeskAppearance.accent)
                    Text("没有符合条件的 IPA").font(.system(size: 13, weight: .semibold))
                    Button("清除筛选并显示全部（\(files.count)）", action: showAll)
                        .buttonStyle(.link).font(.system(size: 12))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 26, weight: .light))
                        .foregroundStyle(DeskAppearance.accent).frame(width: 54, height: 54)
                        .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
                    Text("将 IPA 拖到这里").font(.system(size: 14, weight: .semibold))
                    Button("添加 IPA…", action: browse).buttonStyle(DeskPrimaryButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 12).strokeBorder(DeskAppearance.accent.opacity(0.25),
                    style: StrokeStyle(lineWidth: 1, dash: [6, 5]))).padding(16)
            }

            if !files.isEmpty {
                Divider()
                footer(results, total: files.count)
            }
        }
        .deskCard()
        .contentShape(Rectangle())
        .onChange(of: results.visible, initial: true) { _, files in visibleFiles = files }
        .onChange(of: !results.hidden(in: chosen).isEmpty, initial: true) { _, hidden in
            hasHiddenSelection = hidden
        }
        .onChange(of: filter) { collapsed.removeAll() }
        .onChange(of: query) { collapsed.removeAll() }
        .onChange(of: grouped) { collapsed.removeAll() }
        .task(id: scan) {
            scanFinished = false
            let initial = chosen
            await scan.run(cache: { statuses },
                           listed: { cachedListing = $0 },
                           apply: { statuses = $0 }, retryUnknown: retryUnknown,
                           observed: { facts in
                               observedFiles = facts
                               if initial == chosen, chosen.discardChanged(facts) { changedSelection() }
                           })
            if !Task.isCancelled {
                retryUnknown = false
                scanFinished = true
            }
        }
    }

    private func retryListing() {
        showPendingRead = false
        slowRead = false
        cachedListing = nil
        retry &+= 1
    }

    private func refreshStatuses() {
        retryUnknown = true
        retry &+= 1
    }

    private func showAll() {
        query = ""
        filter = .all
        collapsed.removeAll()
    }

    private func toolbar(_ results: IPAListResults) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(IPAListFilter.allCases, id: \.self) { item in
                    if item != .unknown || filter == .unknown || results.counts[.unknown] != nil {
                        IPAFilterButton(title: item.rawValue, count: results.counts[item, default: 0],
                                        active: filter == item) { filter = item }
                            .help(item.help)
                    }
                }
            }
            .fixedSize()
            IPALibrarySearchField(prompt: "应用名、Bundle ID 或文件名", query: $query)
            IPAListOptions(sort: $sortOrderRaw, compact: $compactRows, grouped: $grouped, manual: manual, refresh: refreshStatuses)
        }
        .padding(.horizontal, 14).padding(.bottom, 9)
    }

    private func footer(_ results: IPAListResults, total: Int) -> some View {
        let hidden = results.hidden(in: chosen).count
        let allSelected = results.allSelected(in: chosen)
        return HStack(spacing: 10) {
            Button(allSelected ? "取消当前结果" : "全选当前结果") {
                if allSelected { imports.deselect(Set(results.selectable.map(\.id))) }
                results.toggleAll(in: &chosen)
            }
            .disabled(results.selectable.isEmpty)
            .help("只改变当前显示并能核对的文件，不影响其他勾选")
            Text(results.visible.count == total ? "共 \(total) 份" : "显示 \(results.visible.count) / \(total) 份")
                .foregroundStyle(.secondary)
            if results.visible.count != total && hidden == 0 {
                Button("显示全部", action: showAll).buttonStyle(.link)
            }
            Spacer(minLength: 4)
            if selection.isEmpty {
                if results.rows.contains(where: { $0.category == .unknown }) {
                    Button("重新读取 IPA", action: refreshStatuses).buttonStyle(.link)
                } else {
                    Text("单击勾选 IPA，可同时选择多份").foregroundStyle(.secondary)
                }
            } else {
                IPASelectionSummary(selection: chosen, hidden: hidden, showAll: showAll) {
                    imports.deselect(Set(chosen.files))
                    chosen = IPASelection()
                }
            }
        }
        .font(.system(size: 11)).lineLimit(1).controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func sectionHeader(_ category: IPAListCategory, rows: [IPAListResults.Row]) -> some View {
        let isCollapsed = collapsed.contains(category)
        let count = rows.filter { chosen.stamps[$0.id] != nil }.count
        return HStack(spacing: 8) {
            Button {
                if isCollapsed { collapsed.remove(category) } else { collapsed.insert(category) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).frame(width: 10)
                    Text(category.title).fontWeight(.semibold)
                    Text("\(rows.count)").monospacedDigit()
                    if count > 0 { Text("已选 \(count)").foregroundStyle(DeskAppearance.accent) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary)
            Spacer()
            if category == .unknown {
                Button("重新读取", action: refreshStatuses).buttonStyle(.borderless)
            } else if !isCollapsed {
                Button("全选\(category.title)") { IPAListResults.select(rows, into: &chosen) }
                    .buttonStyle(.borderless)
                    .disabled(!rows.contains { $0.file.stamp != nil && chosen.stamps[$0.id] == nil })
            }
        }
        .font(.system(size: 11)).controlSize(.small)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 7))
    }

    private func modelHint(_ row: IPAListResults.Row) -> IPAModelHint? {
        guard row.category == .encrypted, let metadata = row.file.entry?.metadata else { return nil }
        return IPAModelHint.resolve(metadata, profiles: profiles, selected: selectedAccount,
                                    selectors: modelSelectors, states: modelCheckStates)
    }

    private func fileRows(_ rows: [IPAListResults.Row], external: Set<URL>) -> some View {
        ForEach(rows) { row in
            let selected = chosen.stamps[row.id] != nil
            let hint = modelHint(row)
            HStack(spacing: 2) {
                Button {
                    toggle(row)
                } label: {
                    fileRow(row, selected: selected, external: external.contains(row.id), hint: hint)
                }
                .buttonStyle(.plain)
                .deskHover()
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(!selected && row.file.stamp == nil)

                if let account = hint?.account {
                    Button("切换") { switchAccount(account) }
                        .help(hint?.text ?? "切换档案")
                        .controlSize(.mini).disabled(!canSwitchAccount)
                    rowStatus(row)
                        .padding(.leading, 7).padding(.trailing, 9)
                        .padding(.vertical, compactRows ? 5 : 7)
                        .contentShape(Rectangle())
                        .onTapGesture { toggle(row) }
                }
            }
            .background(selected ? DeskAppearance.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? DeskAppearance.accent.opacity(0.3) : .clear, lineWidth: 1)
                .allowsHitTesting(false))
            .contextMenu {
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([row.id]) }
                Button("安装到设备…") {
                    if let stamp = row.file.stamp { sendToDevice(row.id, stamp) }
                }.disabled(row.file.stamp == nil || !canSwitchAccount)
                Button("查看解密报告") {
                    if let stamp = row.file.stamp { viewReport(row.id, stamp) }
                }.disabled(row.file.stamp == nil)
                if row.category == .unknown { Button("重新读取 IPA", action: refreshStatuses) }
                Divider()
                manual.removeButton(for: row.id)
                Button("移到废纸篓…", role: .destructive) { trashSingle(row.id, row.file.stamp) }
                    .disabled(!canTrash || row.file.stamp == nil)
            }
        }
    }

    private func toggle(_ row: IPAListResults.Row) {
        if chosen.stamps[row.id] != nil {
            chosen.remove([row.id])
            imports.deselect([row.id])
        } else if let stamp = row.file.stamp {
            chosen.add(row.id, stamp: stamp)
        } else {
            changedSelection()
            retryListing()
        }
    }

    private func statusBadge(_ row: IPAListResults.Row) -> some View {
        let badge: (title: String, symbol: String, tint: Color)
        switch row.category {
        case .encrypted:
            badge = ("未解密", "lock.fill", theme.isDark ? .cyan : Color(red: 0.07, green: 0.37, blue: 0.66))
        case .permasigned:
            let tag = row.file.entry?.metadata.permasignProfileTag ?? ""
            badge = ("已永签 · \(tag)", "checkmark.seal.fill", DeskAppearance.accent)
        case .clear:
            badge = ("已解密", "lock.open.fill", theme.isDark ? .green : Color(red: 0.05, green: 0.46, blue: 0.28))
        case .unknown:
            if row.file.entry != nil {
                badge = ("状态未确认", "questionmark.circle", .secondary)
            } else if !scanFinished {
                badge = ("读取中", "clock", .secondary)
            } else {
                badge = ("读取失败", "exclamationmark.circle", .orange)
            }
        }
        return Label(badge.title, systemImage: badge.symbol)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(badge.tint)
            .background(badge.tint.opacity(0.10), in: Capsule())
            .fixedSize()
    }

    private func hintLabel(_ hint: IPAModelHint) -> some View {
        let color: Color
        switch hint.match {
        case .matched: color = hint.account == nil ? (theme.isDark ? .green : Color(red: 0.05, green: 0.46, blue: 0.28)) : DeskAppearance.accent
        case .missing, .partial: color = theme.isDark ? .orange : Color(red: 0.66, green: 0.32, blue: 0.04)
        case .unconfirmed: color = .secondary
        }
        return Text(hint.text).font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(color).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: 144, alignment: .trailing)
    }

    private func rowStatus(_ row: IPAListResults.Row) -> some View {
        HStack(spacing: 9) {
            statusBadge(row)
            IPALibrarySize(bytes: row.file.entry?.metadata.bytes ?? row.file.stamp?.size)
        }
    }

    private func fileRow(_ row: IPAListResults.Row, selected: Bool, external: Bool, hint: IPAModelHint?) -> some View {
        let entry = row.file.entry
        let detail = row.file.entry?.downloadOrigin(for: row.id, downloads: downloads, profiles: profiles)
        let tooltip = [row.id.path, entry?.metadata.bundleID, detail, hint?.text, entry?.status.title]
            .compactMap { $0 }.joined(separator: "\n")
        return HStack(spacing: 9) {
            Image(systemName: selected ? "checkmark.square.fill" : "square")
                .font(.system(size: 15))
                .foregroundStyle(selected ? DeskAppearance.accent : Color.secondary)
                .accessibilityHidden(true)
            IPALibraryFileLabel(file: row.id, entry: entry, detail: detail, external: external, compact: compactRows)
            Spacer(minLength: 6)
            if let hint { hintLabel(hint) }
            if hint?.account == nil { rowStatus(row) }
        }
        .padding(.horizontal, 9).padding(.vertical, compactRows ? 5 : 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(tooltip)
    }
}
