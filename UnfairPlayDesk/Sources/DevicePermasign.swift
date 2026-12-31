import SwiftUI
import AppKit
import UniformTypeIdentifiers

private struct DevicePermasignIPABrowser: View {
    let folder: URL
    let revision: Int
    let provider: AirFairProvider
    @Binding var selection: DeviceIPASelection?
    @Binding var library: DeviceIPALibraryState
    @Binding var cachedListing: Result<[URL], Error>?
    let changedSelection: () -> Void
    let additionalFiles: [URL]
    let manual: ManualIPAEntries
    @Binding var statuses: [URL: IPAStatusEntry]
    let classify: (IPAMetadata) -> DeviceIPAState
    let downloads: [DownloadedIPA]
    let profiles: [Profile]
    let changeFolder: () -> Void
    let pickExternal: () -> Void
    let exportSingle: (URL, Core.FileStamp) -> Void
    let canWriteRecords: Bool
    let trashSingle: (URL, Core.FileStamp?) -> Void
    let trashBatch: (IPASelection) -> Void
    let disabled: Bool

    @Binding var observedFiles: [URL: IPAFileFact]
    let hiddenBatch: () -> Void
    @ViewState private var completedScan: IPAFolderScan?
    @ViewState private var retry = 0
    @ViewState private var showPendingRead = false
    @ViewState private var slowRead = false
    @AppStorage("ipaListSortOrder") private var sortOrderRaw = IPASortOrder.recent.rawValue
    @AppStorage("compactIPAListRows") private var compactRows = false
    @ObservedObject private var theme = DeskTheme.shared

    private var sortOrder: IPASortOrder {
        IPASortOrder(rawValue: sortOrderRaw) ?? .recent
    }

    var body: some View {
        let pinnedList = selection.map { [$0.url.standardizedFileURL] } ?? []
        let scan = IPAFolderScan(folder: folder, revision: revision &+ retry, additionalFiles: additionalFiles, selection: pinnedList)
        let current = cachedListing
        let listedFiles = (try? current?.get()) ?? []
        var seen = Set(listedFiles)
        let external = (additionalFiles + pinnedList).map(\.standardizedFileURL).filter { seen.insert($0).inserted }
        let files = sortOrder.sort(listedFiles + external, statuses: statuses, observed: observedFiles)
        let results = DeviceIPAResults(files: files, statuses: statuses, observed: observedFiles,
                                       finished: completedScan == scan, library: library, classify: classify)
        let hasToolbar = !files.isEmpty || !manual.files.isEmpty || library.batch != nil || library.filter != .all || !library.query.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "folder").font(.system(size: 14)).foregroundStyle(DeskAppearance.accent)
                Text("IPA 库").font(.system(size: 12, weight: .semibold)).fixedSize()
                Text(folder.path).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(folder.path)
                Spacer(minLength: 4)
                if library.batch == nil {
                    Button("更改目录…", action: changeFolder).disabled(disabled)
                    Button("选择其他 IPA…", action: pickExternal).disabled(disabled)
                } else {
                    Text("勾选要移到废纸篓的文件").font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize()
                }
            }
            .controlSize(.small)
            .frame(minHeight: 20)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if current == nil {
                Group {
                    if showPendingRead {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(slowRead ? "等待系统打开文件夹，请检查访问提示或点「更改目录…」。" : "正在扫描默认文件夹中的 IPA…")
                        }
                        .font(.system(size: 12)).foregroundStyle(.secondary)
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
                    Text(error.localizedDescription).lineLimit(1).help(error.localizedDescription)
                    Button("重试") { showPendingRead = false; slowRead = false; cachedListing = nil; retry &+= 1 }.buttonStyle(.link)
                }
                .font(.system(size: 12)).padding(.horizontal, 14).padding(.bottom, 10)
            }

            if hasToolbar {
                toolbar(results)
            }
            Divider()
            if !results.rows.isEmpty {
                list(results, external: Set(external))
            } else if !files.isEmpty || library.filter != .all || !library.query.isEmpty {
                VStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").font(.system(size: 23, weight: .light))
                        .foregroundStyle(DeskAppearance.accent)
                    Text("没有符合条件的 IPA").font(.system(size: 13, weight: .semibold))
                    Button("清除筛选并显示全部（\(files.count)）", action: showAll)
                    .buttonStyle(.link).font(.system(size: 12))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.batch != nil {
                Text("当前没有可选的 IPA").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 26, weight: .light))
                        .foregroundStyle(DeskAppearance.accent).frame(width: 54, height: 54)
                        .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
                    Text("拖入一份 IPA，或从其他文件夹选择").font(.system(size: 14, weight: .semibold))
                    Button("选择 IPA…", action: pickExternal).buttonStyle(DeskPrimaryButtonStyle(compact: true))
                        .disabled(disabled)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 12).strokeBorder(DeskAppearance.accent.opacity(0.25),
                            style: StrokeStyle(lineWidth: 1, dash: [6, 5])))
                .padding(16)
            }

            if hasToolbar {
                Divider()
                footer(results, total: files.count)
            }
        }
        .deskCard()
        .onChange(of: results.includes(selection), initial: true) { _, visible in
            if !visible { selection = nil }
        }
        .onChange(of: results.hidesSelection(library.batch), initial: true) { _, hidden in
            if hidden { hiddenBatch() }
        }
        .onChange(of: results.allAvailable, initial: true) { _, available in
            library.restrictBatch(to: available)
        }
        .onChange(of: provider) {
            if library.batch != nil { library.batch = IPASelection() }
        }
        .onChange(of: folder) {
            library = DeviceIPALibraryState()
            selection = nil
            observedFiles = [:]
        }
        .task(id: scan) {
            let initial = selection
            await scan.run(cache: { statuses },
                           listed: { cachedListing = $0 },
                           apply: { statuses = $0 }, retryUnknown: retry > 0,
                           observed: { facts in
                               observedFiles = facts
                               if let initial, selection == initial,
                                  let fact = facts[initial.url.standardizedFileURL],
                                  !initial.stamp.matchesIPA(fact.stamp) {
                                   selection = nil
                                   changedSelection()
                               }
                               if library.batch?.discardChanged(facts) == true { changedSelection() }
                           })
            if !Task.isCancelled { completedScan = scan }
        }
    }

    private func showAll() {
        library.query = ""
        library.filter = .all
    }

    private func toolbar(_ results: DeviceIPAResults) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(DeviceIPAFilter.allCases, id: \.self) { item in
                    IPAFilterButton(title: item.rawValue, count: results.counts[item, default: 0],
                                    active: library.filter == item) { library.filter = item }
                    .help(filterHelp(item))
                }
                Divider().frame(height: 14).padding(.horizontal, 4)
                Button {
                    selection = nil
                    library.toggleBatch()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: library.batch == nil ? "checklist" : "checkmark")
                            .frame(width: 14)
                        Text(library.batch == nil ? "多选" : "完成")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .foregroundStyle(library.batch == nil ? DeskAppearance.accent : Color.white)
                    .background(library.batch == nil ? Color.clear : DeskAppearance.activeFill,
                                in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .help(library.batch == nil ? "多选当前结果中的 IPA 移到废纸篓" : "退出多选")
            }
            .fixedSize()

            IPALibrarySearchField(prompt: "应用名、Bundle ID 或文件名", query: $library.query)

            IPAListOptions(sort: $sortOrderRaw, compact: $compactRows, manual: manual) { retry &+= 1 }
        }
        .padding(.horizontal, 14).padding(.bottom, 9)
    }

    private func filterHelp(_ item: DeviceIPAFilter) -> String {
        switch item {
        case .all: "显示搜索范围内的所有 IPA"
        case .matched: "已是 \(provider.profileTag) 格式，无需转换。设备授权请看上方设备栏。"
        case .convertible: "其他通道的永签包，或已找到匹配模型的原包"
        }
    }

    private func list(_ results: DeviceIPAResults, external: Set<URL>) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(results.rows) { row in
                    let file = row.id
                    let selected = library.batch.map { $0.stamps[file] != nil } ?? (selection?.url.standardizedFileURL == file)
                    Button {
                        if let stamp = row.stamp {
                            if library.batch != nil {
                                library.toggle(file, stamp: stamp)
                            } else {
                                selection = selected ? nil : DeviceIPASelection(url: file, stamp: stamp)
                            }
                        }
                    } label: {
                        rowView(row, selected: selected, external: external.contains(file))
                    }
                    .buttonStyle(.plain)
                    .deskHover()
                    .background(selected ? DeskAppearance.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(selected ? DeskAppearance.accent.opacity(0.3) : .clear, lineWidth: 1))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .disabled(disabled || row.stamp == nil)
                    .contextMenu {
                        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        if library.batch == nil { manual.removeButton(for: file) }
                        if library.batch == nil, let stamp = row.stamp {
                            if row.state.canAttempt && row.state.group != .matched {
                                Button(row.state.needsVerification ? "尝试导出 .\(provider.profileTag).ipa…" : "仅导出 .\(provider.profileTag).ipa…") {
                                    exportSingle(file, stamp)
                                }.disabled(disabled || !canWriteRecords)
                            }
                            Divider()
                            Button("移到废纸篓…", role: .destructive) { trashSingle(file, stamp) }.disabled(disabled || !canWriteRecords)
                        } else if let batch = library.batch, selected {
                            Divider()
                            trashButton(batch, available: results.available)
                        }
                    }
                }
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func trashButton(_ selected: IPASelection, available: IPASelection) -> some View {
        Button(role: .destructive) {
            guard library.batch == selected, selected.isContained(in: available) else { return }
            trashBatch(selected)
        } label: {
            Label("移到废纸篓（\(selected.files.count)）…", systemImage: "trash")
        }
        .disabled(!canWriteRecords || disabled || selected.files.isEmpty || !selected.isContained(in: available))
    }

    private func footer(_ results: DeviceIPAResults, total: Int) -> some View {
        HStack(spacing: 10) {
            if let selected = library.batch {
                let available = results.available
                let allSelected = !available.files.isEmpty && available.isContained(in: selected)
                let hidden = selected.files.filter { available.stamps[$0] == nil }.count
                Button(allSelected ? "取消当前结果" : "全选当前结果") {
                    library.toggleAll(available)
                }
                .disabled(disabled || available.files.isEmpty)
                .help("只改变当前结果的勾选，保留其他筛选下的选择")
                if selected.files.isEmpty {
                    Text("可选 \(available.files.count) 份").foregroundStyle(.secondary)
                } else {
                    IPASelectionSummary(selection: selected, hidden: hidden, showAll: showAll) {
                        library.batch = IPASelection()
                    }.disabled(disabled)
                }
                Spacer(minLength: 2)
                trashButton(selected, available: available).foregroundStyle(.red)
            } else {
                Text(results.rows.count == total ? "共 \(total) 份" : "显示 \(results.rows.count) / \(total) 份")
                    .foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 6)
                if let sel = selection {
                    let name = statuses.pinnedEntry(for: sel.url, stamp: sel.stamp)?.metadata.name ?? sel.url.lastPathComponent
                    Text("已选 \(name)").fontWeight(.semibold).foregroundStyle(DeskAppearance.accent)
                        .lineLimit(1).truncationMode(.middle)
                    Button("取消选择") { selection = nil }.buttonStyle(.borderless).disabled(disabled)
                } else if library.filter == .all {
                    Text("单击选择 IPA，点「多选」可批量移到废纸篓").foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(filterHelp(library.filter)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .font(.system(size: 11)).controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func stateBadge(_ state: DeviceIPAState) -> some View {
        let success = theme.isDark ? Color.green : Color(red: 0.05, green: 0.46, blue: 0.28)
        let warning = theme.isDark ? Color.orange : Color(red: 0.66, green: 0.32, blue: 0.04)
        let badge: (label: String, icon: String, tint: Color, detail: String)
        switch state {
        case .matched(let target):
            badge = ("已匹配 · \(target.profileTag)", "checkmark.circle.fill", success, filterHelp(.matched))
        case .cross(let source, let target):
            badge = ("可转换 · \(source.profileTag) → \(target.profileTag)", "arrow.triangle.2.circlepath", DeskAppearance.accent, "可转换 · 无需账户模型")
        case .model(let name):
            badge = ("可转换", "arrow.right.circle.fill", DeskAppearance.accent, "匹配模型 · \(name)")
        case .candidate(let name):
            badge = ("匹配待确认", "questionmark.circle", warning, "模型 \(name) 与文件的匹配关系尚未确认，可手动尝试")
        case .checkingModel:
            badge = ("校验模型中", "clock", .secondary, "正在校验本地账户模型")
        case .missingModel:
            badge = ("缺少匹配模型", "exclamationmark.circle", warning, "请先在「账户与模型」导入对应模型")
        case .clear:
            badge = ("已解密 · 不支持永签", "lock.open", .secondary, "已解密或无加密标记，不支持永签")
        case .unknown:
            badge = ("状态未确认", "questionmark.circle", .secondary, "无法确认文件或许可信息，可在列表选项中重新读取")
        case .reading:
            badge = ("读取中", "clock", .secondary, "正在读取文件信息")
        case .unreadable:
            badge = ("读取失败", "exclamationmark.circle", warning, "请检查文件和访问权限，在列表选项中重新读取")
        }
        return Label(badge.label, systemImage: badge.icon)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(badge.tint)
            .background(badge.tint.opacity(0.10), in: Capsule())
            .fixedSize()
            .help(badge.detail)
    }

    private func rowView(_ row: DeviceIPAResults.Row, selected: Bool, external: Bool) -> some View {
        let file = row.id
        let entry = row.entry
        let model: String? = {
            if case .model(let name) = row.state { return "模型 · \(name)" }
            return nil
        }()
        return HStack(spacing: 9) {
            if library.batch != nil {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15))
                    .foregroundStyle(selected ? DeskAppearance.accent : Color.secondary)
                    .accessibilityHidden(true)
            }
            IPALibraryFileLabel(file: file, entry: entry, detail: model ?? entry?.downloadOrigin(for: file, downloads: downloads, profiles: profiles),
                                external: external, compact: compactRows)
            Spacer(minLength: 6)
            stateBadge(row.state)
            IPALibrarySize(bytes: entry?.metadata.bytes ?? row.stamp?.size)
            if library.batch == nil {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(selected ? DeskAppearance.accent : Color.secondary.opacity(0.35))
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, compactRows ? 5 : 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(file.path)
    }
}

extension ContentView {
    func resolveC1F2Model(for file: URL, target: AirFairProvider? = nil,
                          pinnedStamp: Core.FileStamp? = nil) -> C1F2ModelResolution {
        let canonical = file.standardizedFileURL
        let stamp = pinnedStamp ?? selectedIPAs.stamps[canonical]
        let metadata = ipaStatuses.pinnedEntry(for: canonical, stamp: stamp)?.metadata
        return resolveC1F2Model(metadata: metadata, provider: target ?? activeAirFairProvider)
    }

    private func resolveC1F2Model(metadata: IPAMetadata?, provider: AirFairProvider) -> C1F2ModelResolution {
        C1F2ModelResolution.resolve(
            metadata: metadata,
            target: provider,
            root: store.root,
            profiles: store.profiles,
            selected: store.selected,
            selectors: store.modelSelectors,
            states: store.modelCheckStates,
            selectedModelReady: store.canUseSelected && store.modelReady && store.profileURL != nil
        )
    }

    private func deviceIPAState(_ metadata: IPAMetadata, target: AirFairProvider) -> DeviceIPAState {
        let resolution = resolveC1F2Model(metadata: metadata, provider: target)
        let checking = store.profiles.contains { profile in
            let state = store.modelCheckStates[profile.id]
            return !profile.isDeletingInProgress && (state == nil || state == .checking)
        }
        return .classify(metadata, resolution: resolution, selectors: store.modelSelectors, checking: checking)
    }

    // Rebuild visibility from the same row data as the browser. A model refresh
    // can hide a file even when the query, filter and file stamp did not change.
    func visibleDeviceRows(_ files: [URL]) -> DeviceIPAResults {
        let folder = defaultDownloadFolder.standardizedFileURL
        let listed = (try? folderListings[folder]?.get()) ?? []
        let pinned = deviceSelection.map { [$0.url] } ?? []
        let known = Set((listed + ipaLibraryFiles + pinned).map(\.standardizedFileURL))
        return DeviceIPAResults(
            files: files.filter(known.contains), statuses: ipaStatuses, observed: deviceObservedFiles,
            finished: true, library: deviceLibrary, classify: { deviceIPAState($0, target: activeAirFairProvider) }
        )
    }

    func visibleDeviceBatch(_ batch: IPASelection) -> Bool {
        deviceLibrary.batch == batch && batch.isContained(in: visibleDeviceRows(batch.files).available)
    }

    func selectDeviceIPA(_ url: URL, expected: Core.FileStamp? = nil, navigate: Bool = false) {
        guard !runner.busy else { return }
        let file = url.standardizedFileURL
        let origin = page
        let request = fileActions.begin(.device)
        Task { @MainActor in
            let (fact, hidden) = await Task.detached(priority: .userInitiated) {
                (IPAFileFact.readable(file), hiddenFromIPAListing(file))
            }.value
            guard fileActions.finish(request), page == origin, !runner.busy else { return }
            guard let stamp = fact.stamp, expected?.matchesIPA(stamp) != false else {
                selectionChangedNotice()
                return
            }
            applyDeviceSelection(file, stamp: stamp, hidden: hidden)
            if navigate {
                if page == .device { deviceScanner.refreshIfNeededOnFocus() }
                page = .device
            }
        }
    }

    func applyDeviceSelection(_ file: URL, stamp: Core.FileStamp, hidden: Bool = false) {
        deviceLibrary = DeviceIPALibraryState()
        deviceSelection = DeviceIPASelection(url: file, stamp: stamp)
        rememberImports([(file, stamp)], hidden: hidden ? [file] : [])
        refreshIPAReferences()
        Task { @MainActor in
            let scanned = await IPAStatusScanner.read([file], cached: ipaStatuses)
            if deviceSelection == DeviceIPASelection(url: file, stamp: stamp),
               let entry = scanned[file], stamp.matchesIPA(entry.stamp) {
                ipaStatuses[file] = entry
            }
        }
    }

    func openInDevicePermasign(_ url: URL, expected: Core.FileStamp? = nil) {
        selectDeviceIPA(url, expected: expected, navigate: true)
    }

    private var canDropDeviceIPA: Bool {
        page == .device && deviceLibrary.batch == nil && !runner.busy
    }

    func acceptDroppedDeviceIPA(_ providers: [NSItemProvider]) -> Bool {
        guard canDropDeviceIPA, let first = providers.first else { return false }
        fileActions.cancel(.device)
        guard providers.count == 1 else {
            noticeText = "设备页一次只能选择一份 IPA。请单独拖入，或前往「解密与验证」批量添加。"
            return false
        }
        let request = fileActions.begin(.device)
        _ = first.loadObject(ofClass: URL.self) { url, _ in
            DispatchQueue.main.async {
                guard fileActions.finish(request), canDropDeviceIPA else { return }
                guard let url, url.isFileURL, url.pathExtension.lowercased() == "ipa" else {
                    noticeText = "请拖入 .ipa 格式的应用包。"
                    return
                }
                selectDeviceIPA(url)
            }
        }
        return true
    }

    var c1f2EligibleSelectedIPAs: [URL] {
        let target = activeAirFairProvider.profileTag
        return inputIPAs.filter { file in
            let metadata = selectedMetadata(file)
            return metadata?.status != .clear && metadata?.permasignProfileTag != target
        }
    }

    // The save panel runs a nested event loop. A refresh may discard a selection,
    // resolve a previously unknown file or change the current account.
    struct ExportContext: Equatable {
        enum Source: Equatable {
            case library(IPASelection)
            case device(DeviceIPASelection?, URL, Core.FileStamp, DeviceIPAState)
        }
        let source: Source
        let account: UUID?
        let provider: AirFairProvider
        let resolutions: [C1F2ModelResolution]
    }

    func currentExportContext(inputs: [URL], stamps: [URL: Core.FileStamp]) -> ExportContext? {
        guard store.canWriteRecords, !runner.busy, !inputs.isEmpty else { return nil }
        let source: ExportContext.Source
        switch page {
        case .decrypt:
            guard !imports.pending, !hasHiddenSelection, selectedIPAs.stamps == stamps,
                  c1f2EligibleSelectedIPAs == inputs else { return nil }
            source = .library(selectedIPAs)
        case .device:
            // A context-menu action can target a row other than the selected one.
            guard deviceLibrary.batch == nil, inputs.count == 1, let file = inputs.first,
                  let stamp = stamps[file.standardizedFileURL],
                  let row = visibleDeviceRows([file.standardizedFileURL]).rows.first,
                  row.entry?.matchesPinned(stamp) == true, stamp.matchesIPA(row.stamp),
                  row.state.canAttempt, row.state.group != .matched else { return nil }
            source = .device(deviceSelection, row.id, stamp, row.state)
        default:
            return nil
        }
        let resolutions = inputs.map { resolveC1F2Model(for: $0, pinnedStamp: stamps[$0.standardizedFileURL]) }
        return ExportContext(source: source, account: store.selected, provider: activeAirFairProvider, resolutions: resolutions)
    }

    var deviceView: some View {
        let folder = defaultDownloadFolder.standardizedFileURL
        let provider = activeAirFairProvider
        return VStack(alignment: .leading, spacing: 11) {
            deviceCompactBar
            DevicePermasignIPABrowser(
                folder: folder,
                revision: ipaFolderRevision,
                provider: provider,
                selection: Binding(get: { deviceSelection }, set: {
                    fileActions.cancel(.device)
                    deviceSelection = $0
                }),
                library: $deviceLibrary,
                cachedListing: folderListingBinding(for: folder),
                changedSelection: selectionChangedNotice,
                additionalFiles: ipaLibraryFiles,
                manual: manualEntries,
                statuses: Binding(get: { ipaStatuses }, set: { entries in
                    if folder == defaultDownloadFolder.standardizedFileURL { ipaStatuses = entries }
                }),
                classify: { deviceIPAState($0, target: provider) },
                downloads: downloadedIPAs,
                profiles: store.profiles,
                changeFolder: { chooseDefaultDownloadFolder() },
                pickExternal: {
                    fileActions.cancel(.device)
                    chooseIPA(in: defaultDownloadFolder) { selectDeviceIPA($0) }
                },
                exportSingle: { file, stamp in
                    convertIPAsToC1F2([file], stamps: [file.standardizedFileURL: stamp], directSave: false)
                },
                canWriteRecords: store.canWriteRecords,
                trashSingle: trashSingleIPA,
                trashBatch: { requestIPATrash(.device($0)) },
                disabled: runner.busy,
                observedFiles: $deviceObservedFiles,
                hiddenBatch: { invalidateHiddenTrash(on: .device) }
            )
            .overlay {
                if canDropDeviceIPA && draggingDeviceIPA {
                    RoundedRectangle(cornerRadius: 16).fill(DeskAppearance.accent.opacity(0.07))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DeskAppearance.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 4])))
                        .allowsHitTesting(false)
                }
            }
            .animation(smooth, value: draggingDeviceIPA)
            if deviceLibrary.batch == nil {
                deviceActionFooter.disabled(fileActions.pending == .device)
            }
        }
        .padding(.bottom, 16)
        .frame(maxWidth: DeskAppearance.contentWidth, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        .onAppear {
            #if !DESK_TESTING
            deviceScanner.startMonitoringSignals(DeviceUSBMonitor.shared?.signals)
            #endif
            store.refreshAllModels()
        }
        .onChange(of: deviceLibrary.batch != nil) { fileActions.cancel(.device) }
        .onChange(of: folder) { fileActions.cancel(.device) }
        .onDrop(of: canDropDeviceIPA ? [UTType.fileURL.identifier] : [], isTargeted: $draggingDeviceIPA) { providers in
            acceptDroppedDeviceIPA(providers)
        }
    }

    private var airfairProviderMenu: some View {
        let current = activeAirFairProvider
        return Menu {
            Picker("Authorization Service", selection: $airfairProviderRaw) {
                ForEach(AirFairProvider.allCases) { item in
                    Text("\(item.displayName) · \(item.primaryHost)").tag(item.rawValue)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("清除本机同步历史记录") {
                Task { @MainActor in
                    if await deviceScanner.clearLocalSyncRecordsAsync() {
                        showCompletion("已清除本机同步历史记录", duration: 3)
                    } else {
                        alertText = deviceScanner.syncHistoryLockError ?? "本机设备同步历史记录当前无法锁定或修改，未执行清除。"
                    }
                }
            }
            .disabled(runner.busy || !deviceScanner.hasAnyLocalSyncRecords)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "server.rack").font(.system(size: 10.5))
                Text(current.displayName)
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(DeskAppearance.background, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(runner.busy)
        .help("AirFair authorization service · \(current.displayName) · \(current.primaryHost)")
    }

    private var deviceCompactBar: some View {
        let provider = activeAirFairProvider
        return HStack(spacing: 12) {
            if let err = deviceScanner.errorMessage {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text("设备状态读取未完成")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.orange)
                    Text(err).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).help(err)
                }
                Spacer(minLength: 8)
                airfairProviderMenu
            } else if let active = deviceScanner.selectedDevice {
                let syncState = deviceScanner.airFairState(for: active, provider: provider)
                Image(systemName: active.productType.lowercased().contains("ipad") ? "ipad" : "iphone")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(DeskAppearance.accent)
                    .frame(width: 30, height: 30)
                    .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    Group {
                        if deviceScanner.devices.count > 1 {
                            Menu {
                                ForEach(deviceScanner.devices) { dev in
                                    Button {
                                        deviceScanner.selectDevice(dev.udid)
                                    } label: {
                                        Text("\(dev.name) (\(dev.systemSummary))")
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(active.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .disabled(runner.busy)
                        } else {
                            Text(active.name).font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }.help(active.name)
                    if !active.systemSummary.isEmpty {
                        Text(active.systemSummary).font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(1).help(active.systemSummary)
                    }
                    if let hint = active.statusHint, !hint.isEmpty, !active.paired {
                        Text(hint).font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(1)
                    } else {
                        Text(active.udid).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                            .textSelection(.enabled).lineLimit(1)
                    }
                }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()

                airfairProviderMenu

                if active.paired {
                    let badge = syncState.badge
                    let style: (symbol: String, color: Color) = switch badge {
                    case .authorized: ("checkmark.seal.fill", .green)
                    case .pending: ("clock", .orange)
                    case .unknown: ("questionmark.circle", .secondary)
                    }
                    let detail = syncState.badgeHelp(for: provider)
                    Label(badge.rawValue, systemImage: style.symbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(style.color)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(style.color.opacity(0.1), in: Capsule())
                        .help(detail)
                        .accessibilityHint(detail)
                } else {
                    Label("待信任配对", systemImage: "lock.iphone")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.orange)
                }

                Button(action: syncSelectedDeviceAirFair) {
                    Label("同步授权", systemImage: "checkmark.seal")
                }
                .controlSize(.small)
                .disabled(runner.busy || !active.paired)
                .help("向第三方 \(provider.primaryHost) 发送设备 FairPlay 握手信息以同步 \(provider.profileTag) Keybag 授权")
            } else if !deviceScanner.devices.isEmpty {
                Image(systemName: "iphone.slash")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text("原选设备“\(deviceScanner.disconnectedDeviceName ?? "已选设备")”已断开")
                        .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.orange)
                    Text("为避免误操作其他已连接设备，请手动重新选择目标设备。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                airfairProviderMenu
                Menu {
                    ForEach(deviceScanner.devices) { dev in
                        Button {
                            deviceScanner.selectDevice(dev.udid)
                        } label: {
                            Text("\(dev.name) (\(dev.systemSummary))")
                        }
                    }
                } label: {
                    Label("选择设备 (\(deviceScanner.devices.count))", systemImage: "iphone")
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(runner.busy)
            } else {
                Image(systemName: "cable.connector")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(DeskAppearance.accent)
                    .frame(width: 30, height: 30)
                    .background(DeskAppearance.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(deviceScanner.hasScanned ? "未检测到已连接的 iPhone 或 iPad" : "正在扫描连接的设备…")
                        .font(.system(size: 12, weight: .medium))
                    Text(deviceScanner.disconnectedDeviceName.map { "“\($0)”已断开连接；未连设备也可在下方直接离线导出 .\(provider.profileTag).ipa。" }
                         ?? "通过 USB 连接解锁设备后点右侧刷新；未连设备也可在下方直接导出 .\(provider.profileTag).ipa。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                airfairProviderMenu
            }

            if let stagingWarn = deviceScanner.stagingRecoveryWarning {
                Image(systemName: "doc.badge.exclamationmark").foregroundStyle(.orange)
                    .help(stagingWarn)
                    .accessibilityLabel(stagingWarn)
            }
            if let lockErr = deviceScanner.syncHistoryLockError {
                Image(systemName: "lock.trianglebadge.exclamationmark").foregroundStyle(.orange)
                    .help(lockErr)
                    .accessibilityLabel(lockErr)
            }
            if deviceScanner.usbMonitoringUnavailable || deviceScanner.muxMonitoringDegraded {
                let message = deviceScanner.usbMonitoringUnavailable
                    ? "无法监听设备插拔，请手动刷新。"
                    : "usbmuxd 设备监听暂不可用，正在后台重试订阅；期间请手动刷新。"
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    .help(message)
                    .accessibilityLabel(message)
            }
            Button {
                deviceScanner.refresh(afterChange: true)
            } label: {
                ZStack {
                    if deviceScanner.refreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise").font(.system(size: 12))
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(deviceScanner.refreshing ? "正在刷新设备列表…" : "刷新已连接设备")
            .disabled(runner.busy)
        }
        .frame(minHeight: 34)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .deskCard(cornerRadius: 12)
        .transaction { $0.animation = nil }
    }

    private var deviceActionFooter: some View {
        let provider = activeAirFairProvider
        let selectedURL = deviceSelection?.url.standardizedFileURL
        let state = deviceSelection.flatMap { selected -> DeviceIPAState? in
            guard let entry = ipaStatuses.pinnedEntry(for: selected.url, stamp: selected.stamp) else { return nil }
            return deviceIPAState(entry.metadata, target: provider)
        }
        let visible = selectedURL.map { visibleDeviceRows([$0]).includes(deviceSelection) } ?? false
        let canConvert = visible && store.canWriteRecords && !runner.busy && state?.canAttempt == true
        let canInstall = canConvert && deviceScanner.selectedDevice?.paired == true
        let isAlreadyTarget = state?.group == .matched
        let tentative = state?.needsVerification == true

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Toggle("安装前自动同步 AirFair 授权", isOn: $autoSyncBeforeDeviceInstall)
                    .toggleStyle(.checkbox).font(.system(size: 11)).disabled(runner.busy)
                Toggle("转换时在默认目录保留 .\(provider.profileTag).ipa 副本", isOn: $keepConvertedC1F2IPA)
                    .toggleStyle(.checkbox).font(.system(size: 11))
                    .disabled(runner.busy || isAlreadyTarget)
                    .help(isAlreadyTarget
                          ? "所选 IPA 已是 .\(provider.profileTag) 永签格式，安装时无需转换"
                          : "转换后安装时，同时在默认目录保留转换后的 .\(provider.profileTag).ipa 副本")
                Spacer(minLength: 6)
                if state == .missingModel {
                    Text("请先导入匹配此包的账户模型").font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1)
                } else if state == .clear {
                    Text("已解密包不支持永签，请选未解密包").font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1)
                }
            }
            if autoSyncBeforeDeviceInstall {
                Label("同步授权会将设备 UDID、FairPlay 证书与 afsync.rq 发送至第三方 \(provider.primaryHost)（不发送 Apple ID 或本地模型）",
                      systemImage: "info.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 10) {
                Button(action: permasignAndInstallToSelectedDevice) {
                    Label(tentative ? "尝试安装到设备" : "安装到设备", systemImage: "iphone.and.arrow.forward")
                }
                .buttonStyle(DeskPrimaryButtonStyle(compact: false))
                .disabled(!canInstall)
                .help(autoSyncBeforeDeviceInstall
                      ? "安装到设备 · \(provider.displayName) · 已开启安装前自动同步授权"
                      : "安装到设备 · \(provider.displayName)")

                if !isAlreadyTarget {
                    Button(tentative ? "尝试导出 .\(provider.profileTag).ipa…" : "仅导出 .\(provider.profileTag).ipa…") {
                        if let selectedURL {
                            convertIPAsToC1F2([selectedURL], stamps: deviceSelection.map { [$0.url.standardizedFileURL: $0.stamp] } ?? [:], directSave: false)
                        }
                    }
                    .controlSize(.regular)
                    .disabled(!canConvert)
                }

                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .deskCard(cornerRadius: 12)
    }

    private func isAirFairPrivacyAccepted(for provider: AirFairProvider) -> Bool {
        switch provider {
        case .i4:
            return airfairPrivacyAcceptedI4
        case .threeU:
            return airfairPrivacyAccepted
        }
    }

    private func setAirFairPrivacyAccepted(for provider: AirFairProvider) {
        switch provider {
        case .i4:
            airfairPrivacyAcceptedI4 = true
        case .threeU:
            airfairPrivacyAccepted = true
        }
    }

    private func withAirFairPrivacyConsent(for provider: AirFairProvider, confirmTitle: String, perform: @escaping () -> Void) {
        if isAirFairPrivacyAccepted(for: provider) {
            perform()
            return
        }
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "hand.raised",
            title: "向第三方 \(provider.serviceTitle) 服务发送设备授权请求？",
            subtitle: "接收方：\(provider.hostsSummary) · 许可：\(provider.profileTag) (\(provider.selectorID))",
            message: "同步 AirFair Keybag 授权需向第三方 \(provider.shortName) 服务发送当前 iOS 设备的握手信息以换取通用 \(provider.profileTag) 授权响应。仅离线导出 .\(provider.profileTag).ipa 不会发送任何网络请求。",
            highlights: [
                "外发数据：设备 UDID、FairPlay 设备类型与证书、ATC Grappa 握手信息及 afsync.rq(.sig)",
                "本地保护：不会发送 Apple ID 密码、登录会话或本机 FairPlay 模型文件",
                "确认后本机将记住此通道选择；若不同意可点取消，关闭自动同步或仅导出 .\(provider.profileTag).ipa"
            ],
            confirmTitle: confirmTitle,
            destructive: false,
            action: {
                setAirFairPrivacyAccepted(for: provider)
                perform()
            }
        )
    }

    func syncSelectedDeviceAirFair() {
        guard !runner.busy else { return }
        guard let device = deviceScanner.selectedDevice else {
            noticeText = "请先连接并选择一台 iOS 设备。"
            return
        }
        guard device.paired else {
            noticeText = device.statusHint ?? "请先解锁设备并信任这台 Mac。"
            return
        }
        let provider = activeAirFairProvider
        let targetUDID = device.udid
        let targetName = device.name
        withAirFairPrivacyConsent(for: provider, confirmTitle: "同意并同步授权") {
            guard !runner.busy,
                  let active = deviceScanner.selectedDevice,
                  DeviceSelectionTracker.canonicalUDID(active.udid) == DeviceSelectionTracker.canonicalUDID(targetUDID),
                  active.paired else {
                noticeText = "目标设备状态已变化，请重新核对后再试。"
                return
            }
            completionNotice = nil
            let title = "正在同步“\(targetName)”的 \(provider.serviceTitle) (\(provider.profileTag)) 授权"
            runner.launch(tool("ios-sync"), ["sync", "--provider", provider.rawValue, "--udid", active.udid], title: title,
                          privateNames: [targetName, active.name]) { ok in
                if ok {
                    deviceScanner.markSynced(active.udid, provider: provider)
                    showCompletion("\(provider.serviceTitle) 授权同步完成", detail: "\(targetName) · \(provider.profileTag)")
                } else {
                    showOperationFailure(title)
                }
                deviceScanner.refresh(afterChange: true)
            }
        }
    }

    func convertSelectedDecryptIPAsToC1F2() {
        let eligible = c1f2EligibleSelectedIPAs
        guard !eligible.isEmpty else { return }
        convertIPAsToC1F2(eligible, stamps: selectedIPAs.stamps, directSave: saveProcessedIPAsDirectly)
    }

    func convertIPAsToC1F2(_ inputs: [URL], stamps: [URL: Core.FileStamp], directSave: Bool) {
        guard let first = inputs.first, !runner.busy else { return }
        guard let original = currentExportContext(inputs: inputs, stamps: stamps) else {
            selectionChangedNotice()
            return
        }
        let provider = original.provider
        let profileTag = provider.profileTag
        refreshIPAReferences()

        var modelsByFile: [URL: (dir: URL, accountID: UUID)?] = [:]
        for file in inputs {
            guard let pinned = stamps[file.standardizedFileURL] else { selectionChangedNotice(); return }
            switch resolveC1F2Model(for: file, target: provider, pinnedStamp: pinned) {
            case .alreadyTarget:
                noticeText = "所选文件已符合当前目标格式，无需再次转换。"
                return
            case .builtinCrossConvert:
                modelsByFile[file] = nil
            case .model(let dir, let id, _):
                modelsByFile[file] = (dir, id)
            case .clearNotSupported:
                noticeText = "\(file.lastPathComponent) 是已解密 IPA，不含 FairPlay SINF，无法转换为 \(profileTag) 永久签名。"
                return
            case .missingModel(let reason):
                noticeText = "\(file.lastPathComponent)：\(reason)"
                return
            }
        }

        let batch = inputs.count > 1
        let destinationPlan: Core.SaveDestinationPlan
        do {
            if directSave {
                guard let folder = downloadDirectory() else { return }
                destinationPlan = try Core.SaveDestinationPlan.captureDirectory(folder)
            } else if batch {
                let picker = NSOpenPanel()
                picker.directoryURL = defaultDownloadFolder
                picker.canChooseDirectories = true
                picker.canChooseFiles = false
                picker.canCreateDirectories = true
                picker.message = "选择批量转换后的 .\(profileTag).ipa 保存文件夹。"
                picker.prompt = "选择输出文件夹"
                guard picker.runModal() == .OK, let folder = picker.url else { return }
                destinationPlan = try Core.SaveDestinationPlan.captureDirectory(folder)
            } else {
                let picker = NSSavePanel()
                picker.directoryURL = defaultDownloadFolder
                picker.nameFieldStringValue = C1F2Naming.suggestedFilename(for: first, profileTag: profileTag)
                picker.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
                guard picker.runModal() == .OK, let file = picker.url else { return }
                destinationPlan = try Core.SaveDestinationPlan.captureSingleSave(file, protecting: first)
            }
        } catch let error as DeskError {
            noticeText = error.localizedDescription
            return
        } catch {
            alertText = error.localizedDescription
            return
        }

        Task { @MainActor in
            let unchanged = await Task.detached(priority: .userInitiated) {
                stamps.allSatisfy { $0.value.matchesIPA(IPAFileFact.read($0.key).stamp) }
            }.value
            guard unchanged, currentExportContext(inputs: inputs, stamps: stamps) == original else {
                noticeText = "所选文件、账户或目标通道已变化，请核对后重新操作。"
                return
            }
            guard let batchToken = runner.beginBatch("正在转换 \(profileTag) 永久签名", files: inputs) else { return }
            completionNotice = nil
            var completed = 0
            var cancelled = false
            var abandonedSingleSave = false
            var issues: [String] = []
            var outputs: [URL] = []
            var batchCandidates: [Core.BatchPublicationCandidate] = []
            var deferredSaves: [Core.DeferredBatchSaveItem] = []
            defer {
                ipaBatchPosition = nil
                runner.finishBatch(batchToken)
                store.refreshUnscopedJobsCount()
            }

            for (index, input) in inputs.enumerated() {
                if runner.cancelled { cancelled = true; break }
                if batch { ipaBatchPosition = "\(index + 1)/\(inputs.count)" }
                runner.recordStage("正在准备 \(input.lastPathComponent)")
                do {
                    let fact = await Task.detached(priority: .userInitiated) { IPAFileFact.readable(input) }.value
                    if runner.cancelled { cancelled = true; break }
                    guard let expected = stamps[input.standardizedFileURL],
                          expected.matchesIPA(fact.stamp) else {
                        throw DeskError("所选文件已变化或不可读，请核对后重新选择。")
                    }
                    let target: Core.OutputTarget = switch destinationPlan {
                    case .directory(let folder, let dirStamp):
                        try C1F2Naming.unusedTarget(for: input, in: folder, profileTag: profileTag, pinnedParent: dirStamp)
                    case .singleTarget(let captured):
                        captured
                    }
                    runner.protectDiagnosticFile(target.url)
                    let modelEntry = modelsByFile[input] ?? nil
                    let stage = try WorkStage.create(beside: target.url, writer: store.jobWriter, accountID: modelEntry?.accountID)
                    var deferStageCleanup = false
                    defer {
                        if !deferStageCleanup {
                            do { try stage.cleanup() }
                            catch {
                                runner.recordBatchFailure("清理 \(input.lastPathComponent) 临时目录失败", detail: error.localizedDescription)
                                issues.append("\(input.lastPathComponent)：临时目录清理失败。")
                            }
                        }
                        runner.finishCompletion()
                    }

                    var arguments = ["convert-ipa-c1f2", "--target", profileTag, "--input", input.path, "--output", stage.ipa.path]
                    if let modelDir = modelEntry?.dir {
                        arguments += ["--model", modelDir.path]
                    }
                    let title = "正在转换 \(input.lastPathComponent) (\(profileTag))"
                    let ok = await withCheckedContinuation { continuation in
                        runner.launch(tool("unfairplay"), arguments, title: title, holdsCompletion: true, batchID: batchToken) {
                            continuation.resume(returning: $0)
                        }
                    }
                    if runner.cancelled { cancelled = true; break }
                    guard ok else {
                        issues.append(Core.operationError(title: input.lastPathComponent, hint: runner.hint, output: runner.output))
                        continue
                    }

                    guard let producedStamp = try Core.fileStamp(stage.ipa) else {
                        throw DeskError("未找到生成的临时转换输出文件。")
                    }
                    deferStageCleanup = true
                    let suggestedOutputName = target.url.lastPathComponent
                    var registrationIssue: Error?
                    do {
                        try stage.markAwaitingSave(
                            input: input,
                            inputName: input.lastPathComponent,
                            inputStamp: stamps[input.standardizedFileURL] ?? stamps[input],
                            suggestedOutputName: suggestedOutputName,
                            sourceStamp: producedStamp
                        )
                    } catch {
                        registrationIssue = error
                    }
                    if batch {
                        let outcome = await runner.savePublication(to: target.url) {
                            try target.publishFile(stage.ipa, protecting: input,
                                                   forbidding: [stage.directory], expectedSource: producedStamp)
                        }
                        switch outcome {
                        case .success(let publication):
                            stage.markReadyForCleanup()
                            deferStageCleanup = false
                            batchCandidates.append(Core.BatchPublicationCandidate(
                                input: input, publication: publication, reportData: nil, reportReadError: nil
                            ))
                        case .failure(let error):
                            if let registrationIssue {
                                runner.recordBatchFailure("登记 \(input.lastPathComponent) 待保存状态失败", detail: registrationIssue.localizedDescription)
                                issues.append("\(input.lastPathComponent)：待保存登记写入失败，已在原盘临时目录保留完成凭据（\(registrationIssue.localizedDescription)）。")
                            }
                            let failureDetail = registrationIssue.map {
                                "\(error.localizedDescription)（待保存登记写入异常：\($0.localizedDescription)）"
                            } ?? error.localizedDescription
                            let inputStamp = stamps[input.standardizedFileURL] ?? stamps[input]
                            let deferredItem = (try? Core.DeferredBatchSaveItem.register(
                                input: input,
                                inputStamp: inputStamp,
                                suggestedOutputName: suggestedOutputName,
                                stage: stage,
                                failedTarget: target,
                                lastError: failureDetail,
                                sourceStamp: producedStamp,
                                alreadyRegistered: registrationIssue == nil
                            )) ?? Core.DeferredBatchSaveItem(
                                input: input,
                                stage: stage,
                                failedTarget: target,
                                lastError: failureDetail,
                                sourceStamp: producedStamp,
                                inputStamp: inputStamp,
                                suggestedOutputName: suggestedOutputName
                            )
                            deferredSaves.append(deferredItem)
                            continue
                        }
                    } else {
                        guard let publication = await publishCompletedIPA(stage.ipa, destination: target,
                                                                          protecting: input, forbidding: [stage.directory],
                                                                          expectedSource: producedStamp) else {
                            if case .online = stage.stageAvailability() {
                                stage.markReadyForCleanup()
                                deferStageCleanup = false
                            } else if let registrationIssue {
                                issues.append("\(input.lastPathComponent)：原保存目录离线且登记写入失败，已在临时目录保留完成凭据（\(registrationIssue.localizedDescription)）。")
                            }
                            abandonedSingleSave = true
                            continue
                        }
                        stage.markReadyForCleanup()
                        deferStageCleanup = false
                        batchCandidates.append(Core.BatchPublicationCandidate(
                            input: input, publication: publication, reportData: nil, reportReadError: nil
                        ))
                    }
                } catch {
                    runner.recordBatchFailure("转换 \(input.lastPathComponent) 失败", detail: error.localizedDescription)
                    issues.append("\(input.lastPathComponent)：\(error.localizedDescription)")
                }
            }

            if !deferredSaves.isEmpty {
                let recovered = await Core.recoverDeferredBatchSaves(
                    deferredSaves,
                    resolveTarget: { itemInput, folder, dirStamp in
                        try C1F2Naming.unusedTarget(for: itemInput, in: folder, profileTag: profileTag, pinnedParent: dirStamp)
                    },
                    commitSave: { target, stagedIPA, itemInput, forbidden, expectedSource in
                        await runner.savePublication(to: target.url) {
                            try target.publishFile(stagedIPA, protecting: itemInput,
                                                   forbidding: forbidden, expectedSource: expectedSource)
                        }
                    },
                    decide: { remaining in promptBatchSaveRecovery(remaining) },
                    invalid: { failure in presentInvalidSaveLocation(failure) }
                )
                for entry in recovered.saved {
                    batchCandidates.append(Core.BatchPublicationCandidate(
                        input: entry.item.input,
                        publication: entry.publication,
                        reportData: nil,
                        reportReadError: nil
                    ))
                }
                for abandoned in recovered.abandoned {
                    runner.recordBatchFailure("放弃保存 \(abandoned.input.lastPathComponent)", detail: abandoned.lastError)
                    issues.append("\(abandoned.input.lastPathComponent)：未保存（\(abandoned.lastError)）。")
                }
                for failed in recovered.failed {
                    runner.recordBatchFailure("恢复保存 \(failed.item.input.lastPathComponent) 失败", detail: failed.error.localizedDescription)
                    issues.append(failed.error.localizedDescription)
                }
                for failure in recovered.cleanupFailures {
                    runner.recordBatchFailure("清理 \(failure.input.lastPathComponent) 临时目录失败", detail: failure.error.localizedDescription)
                    issues.append("\(failure.input.lastPathComponent)：临时目录清理失败。")
                }
                if !recovered.abandoned.isEmpty {
                    runner.abandonSave()
                }
            }

            if !batchCandidates.isEmpty {
                let finalized = Core.finalizeBatchPublications(batchCandidates)
                completed += finalized.verifiedURLs.count
                outputs.append(contentsOf: finalized.verifiedURLs)
                for unverified in finalized.unverified {
                    let message = "已写入，当前位置无法确认（保存后目标文件发生变化，请在 Finder 中检查 \(unverified.url.lastPathComponent)）。"
                    runner.recordBatchFailure("复核 \(unverified.input.lastPathComponent) 输出失败", detail: message)
                    issues.append("\(unverified.input.lastPathComponent)：\(message)")
                }
            }

            ipaBatchPosition = nil
            runner.finishBatch(batchToken)

            var known = Set(recentIPAOutputs)
            recentIPAOutputs.append(contentsOf: outputs.filter { known.insert($0).inserted })
            if !outputs.isEmpty {
                let scanned = await IPAStatusScanner.read(outputs, cached: ipaStatuses)
                for (k, v) in scanned { ipaStatuses[k] = v }
                ipaFolderRevision += 1
            }
            refreshIPAReferences()

            if cancelled || !issues.isEmpty {
                showBatchIssues(.export(profileTag), completed: completed, total: inputs.count,
                                cancelled: cancelled, issues: issues)
            } else if abandonedSingleSave {
                runner.title = "已放弃保存结果"
            } else {
                showCompletion(
                    completed == 1 ? "已生成 \(profileTag) 永久签名 IPA" : "已生成 \(completed) 份 \(profileTag) 永久签名 IPA",
                    detail: outputs.count == 1 ? outputs.first?.lastPathComponent : nil,
                    duration: 7,
                    file: outputs.first
                )
            }
        }
    }

    func permasignAndInstallToSelectedDevice() {
        guard store.canWriteRecords, !runner.busy else { return }
        guard let device = deviceScanner.selectedDevice, device.paired else {
            noticeText = "请先连接并选择一台已完成信任配对的 iOS 设备。"
            return
        }
        guard let selection = deviceSelection else {
            noticeText = "请先在列表中点击选择一个要安装的 IPA 文件。"
            return
        }
        let provider = activeAirFairProvider
        let input = selection.url.standardizedFileURL
        let expectedStamp = selection.stamp
        let resolution = resolveC1F2Model(for: input, target: provider, pinnedStamp: expectedStamp)
        let modelInfo: (dir: URL, accountID: UUID)?
        let needsConversion: Bool
        switch resolution {
        case .alreadyTarget:
            modelInfo = nil
            needsConversion = false
        case .builtinCrossConvert:
            modelInfo = nil
            needsConversion = true
        case .model(let dir, let accountID, _):
            modelInfo = (dir, accountID)
            needsConversion = true
        case .clearNotSupported:
            noticeText = "已解密的 IPA 不含 FairPlay SINF 记录，无法通过 \(provider.profileTag) 永久签名，请选择原始未解密 IPA。"
            return
        case .missingModel(let reason):
            noticeText = reason
            return
        }

        let keepCopy = needsConversion && keepConvertedC1F2IPA
        let saveFolder: URL?
        if keepCopy {
            guard let folder = downloadDirectory() else { return }
            saveFolder = folder
        } else {
            saveFolder = nil
        }
        let runSync = autoSyncBeforeDeviceInstall
        let targetUDID = device.udid
        let targetDeviceName = device.name

        let executeInstall = {
            guard !runner.busy,
                  let activeDevice = deviceScanner.selectedDevice,
                  DeviceSelectionTracker.canonicalUDID(activeDevice.udid) == DeviceSelectionTracker.canonicalUDID(targetUDID),
                  activeDevice.paired else {
                noticeText = "目标设备已断开或发生变化，请重新确认设备后再试。"
                return
            }
            guard deviceSelection == selection else {
                selectionChangedNotice()
                return
            }
            self.startVerifiedDeviceInstall(
                device: activeDevice,
                deviceName: targetDeviceName,
                provider: provider,
                input: input,
                expectedStamp: expectedStamp,
                modelInfo: modelInfo,
                needsConversion: needsConversion,
                saveFolder: saveFolder,
                runSync: runSync
            )
        }

        if runSync {
            withAirFairPrivacyConsent(for: provider, confirmTitle: "同意并安装到设备", perform: executeInstall)
        } else {
            executeInstall()
        }
    }

    private func startVerifiedDeviceInstall(
        device: ConnectedIOSDevice,
        deviceName: String,
        provider: AirFairProvider,
        input: URL,
        expectedStamp: Core.FileStamp,
        modelInfo: (dir: URL, accountID: UUID)?,
        needsConversion: Bool,
        saveFolder: URL?,
        runSync: Bool
    ) {
        let profileTag = provider.profileTag
        Task { @MainActor in
            guard let batchToken = runner.beginBatch("正在永久签名 (\(profileTag)) 并安装到设备", tool: "ios-sync", files: [input]) else { return }
            completionNotice = nil
            var savedFile: URL?
            var failureMessage: String?
            defer {
                runner.finishBatch(batchToken)
                deviceScanner.refresh(afterChange: true)
            }

            do {
                let fact = await Task.detached(priority: .userInitiated) { IPAFileFact.readable(input) }.value
                guard expectedStamp.matchesIPA(fact.stamp) else {
                    deviceSelection = nil
                    throw DeskError("所选 IPA 已变化或不可读，请重新选择。")
                }

                let stageAnchor = saveFolder?.appendingPathComponent("stage.ipa") ?? store.root.appendingPathComponent("device-install.ipa")
                let stage = try WorkStage.create(beside: stageAnchor, writer: store.jobWriter, accountID: modelInfo?.accountID)
                var cleanupIssue: String?
                defer {
                    do {
                        try stage.cleanup()
                    } catch {
                        let message = "临时文件清理失败：\(error.localizedDescription)"
                        cleanupIssue = message
                        runner.recordBatchFailure("清理临时目录失败", detail: message)
                    }
                    runner.finishCompletion()
                    if let cleanupIssue {
                        taskAlertText = alertText.map { $0 + "\n\n" + cleanupIssue } ?? cleanupIssue
                    }
                }

                // Always upload from the private 0600 snapshot inside stage.directory,
                // never from an externally writable folder path.
                let privateSnapshot = stage.ipa
                if needsConversion {
                    var convArgs = ["convert-ipa-c1f2", "--target", profileTag, "--input", input.path, "--output", privateSnapshot.path]
                    if let dir = modelInfo?.dir {
                        convArgs += ["--model", dir.path]
                    }
                    let converted = await withCheckedContinuation { continuation in
                        runner.launch(tool("unfairplay"), convArgs, title: "正在转换为 \(profileTag) 永久签名", holdsCompletion: true, batchID: batchToken) {
                            continuation.resume(returning: $0)
                        }
                    }
                    if runner.cancelled { return }
                    guard converted else {
                        failureMessage = Core.operationError(title: "转换 \(profileTag) 永久签名", hint: runner.hint, output: runner.output)
                        runner.finishCompletion()
                        taskAlertText = failureMessage
                        return
                    }
                    let postConvertFact = await Task.detached(priority: .userInitiated) { IPAFileFact.read(input) }.value
                    guard expectedStamp.matchesIPA(postConvertFact.stamp) else {
                        deviceSelection = nil
                        throw DeskError("转换期间源 IPA 已变化，已中止安装。")
                    }
                    runner.finishCompletion()

                    if let saveFolder {
                        let saveDirStamp = Core.DirectoryStamp(saveFolder)
                        let target = try C1F2Naming.unusedTarget(for: input, in: saveFolder, profileTag: profileTag, pinnedParent: saveDirStamp)
                        let copyTemp = stage.directory.appendingPathComponent("keep.\(profileTag).ipa")
                        try FileManager.default.copyItem(at: privateSnapshot, to: copyTemp)
                        let copyStamp = try Core.fileStamp(copyTemp)
                        if let publication = await publishCompletedIPA(copyTemp, destination: target,
                                                                       protecting: input, forbidding: [stage.directory],
                                                                       expectedSource: copyStamp),
                           publication.verifiedStamp() != nil {
                            let committed = publication.url.standardizedFileURL
                            savedFile = committed
                            if !recentIPAOutputs.contains(committed) {
                                recentIPAOutputs.append(committed)
                            }
                            let scanned = await IPAStatusScanner.read([committed], cached: ipaStatuses)
                            if let entry = scanned[committed] { ipaStatuses[committed] = entry }
                            ipaFolderRevision += 1
                        }
                    }
                } else {
                    try await runner.fileWork("正在准备受保护的安装快照…") {
                        let resolved = input.resolvingSymlinksInPath()
                        guard expectedStamp.matchesIPA(IPAFileFact.readable(input).stamp),
                              expectedStamp.matchesIPA(try Core.fileStamp(resolved)) else {
                            throw DeskError("所选 IPA 已变化或不可读，请重新选择。")
                        }
                        try FileManager.default.copyItem(at: resolved, to: privateSnapshot)
                        guard expectedStamp.matchesIPA(IPAFileFact.read(input).stamp) else {
                            throw DeskError("复制快照期间源 IPA 发生变化，请重新选择。")
                        }
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateSnapshot.path)
                    }.get()
                }

                if runner.cancelled { return }
                var installArgs = ["install", "--provider", provider.rawValue, "--udid", device.udid, "--ipa", privateSnapshot.path]
                if runSync {
                    installArgs.append("--sync")
                }
                let installTitle = runSync ? "正在通过 \(provider.shortName) 同步授权并安装到“\(deviceName)”" : "正在安装到“\(deviceName)”"
                let installed = await withCheckedContinuation { continuation in
                    runner.launch(tool("ios-sync"), installArgs, title: installTitle, holdsCompletion: true, batchID: batchToken,
                                  privateNames: [deviceName, device.name]) {
                        continuation.resume(returning: $0)
                    }
                }
                if runner.cancelled { return }
                guard installed else {
                    failureMessage = Core.operationError(title: installTitle, hint: runner.hint, output: runner.output)
                    taskAlertText = failureMessage
                    return
                }
                if runSync {
                    deviceScanner.markSynced(device.udid, provider: provider)
                }
            } catch {
                runner.recordBatchFailure("永久签名与安装未完成", detail: error.localizedDescription)
                failureMessage = error.localizedDescription
                taskAlertText = failureMessage
                return
            }

            refreshIPAReferences()
            let appLabel = ipaStatuses.pinnedEntry(for: input, stamp: expectedStamp)?.metadata.name ?? input.deletingPathExtension().lastPathComponent
            showCompletion(
                "已安装到 \(deviceName)",
                detail: savedFile.map { "\(appLabel) · 已保存 \($0.lastPathComponent)" } ?? appLabel,
                duration: 8,
                file: savedFile
            )
        }
    }
}
