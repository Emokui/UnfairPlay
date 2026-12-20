import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum C1F2ModelResolution {
    case alreadyC1F2
    case model(directory: URL, accountID: UUID, profileName: String)
    case clearNotSupported
    case missingModel(String)
}

private enum DeviceIPAFilter: String, CaseIterable {
    case eligible = "可永签"
    case c1f2 = "已是 c1f2"
    case rawEncrypted = "待转换"
    case all = "全部"

    func includes(_ entry: IPAStatusEntry?) -> Bool {
        switch self {
        case .all:
            return true
        case .eligible:
            guard let entry else { return true }
            return entry.status != .clear
        case .c1f2:
            return entry?.metadata.isC1F2Personalized == true
        case .rawEncrypted:
            guard let entry else { return false }
            return entry.status == .encrypted && !entry.metadata.isC1F2Personalized
        }
    }
}

@MainActor
final class DeviceScanner: ObservableObject {
    private static let syncedDefaultsKey = "airfairSyncedDeviceUDIDs"
    @Published private(set) var devices: [ConnectedIOSDevice] = []
    @Published private(set) var selectionTracker = DeviceSelectionTracker()
    @Published private(set) var locallyRecordedUDIDs: Set<String> = DeviceScanner.loadLocallyRecordedSyncedUDIDs()
    @Published private(set) var refreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var hasScanned = false
    private var scanGeneration = UUID()

    private static func loadLocallyRecordedSyncedUDIDs() -> Set<String> {
        Set((UserDefaults.standard.stringArray(forKey: syncedDefaultsKey) ?? []).map(DeviceSelectionTracker.canonicalUDID))
    }

    func markSynced(_ udid: String) {
        let key = DeviceSelectionTracker.canonicalUDID(udid)
        guard !key.isEmpty else { return }
        if locallyRecordedUDIDs.insert(key).inserted {
            UserDefaults.standard.set(Array(locallyRecordedUDIDs).sorted(), forKey: Self.syncedDefaultsKey)
        }
        for index in devices.indices where DeviceSelectionTracker.canonicalUDID(devices[index].udid) == key {
            devices[index].airfairSynced = true
            devices[index].airfairStatus = "synced"
        }
    }

    func airFairState(for device: ConnectedIOSDevice) -> DeviceAirFairState {
        let key = DeviceSelectionTracker.canonicalUDID(device.udid)
        return device.resolvedAirFairState(locallyRecorded: locallyRecordedUDIDs.contains(key))
    }

    func selectDevice(_ udid: String) {
        selectionTracker.select(udid, in: devices)
    }

    var selectedDevice: ConnectedIOSDevice? {
        selectionTracker.activeDevice(in: devices)
    }

    var disconnectedDeviceName: String? {
        selectionTracker.disconnectedDeviceName
    }

    func refresh() {
        let token = UUID()
        scanGeneration = token
        refreshing = true
        Task {
            let outcome = await Self.fetchDevices()
            guard scanGeneration == token else { return }
            refreshing = false
            hasScanned = true
            switch outcome {
            case .success(let list):
                errorMessage = nil
                locallyRecordedUDIDs = Self.loadLocallyRecordedSyncedUDIDs()
                devices = list
                selectionTracker.applyRefresh(list)
            case .failure(let error):
                devices = []
                selectionTracker.clearOnError()
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func fetchDevices() async -> Result<[ConnectedIOSDevice], Error> {
        do {
            try await Core.bundleVerification.value
        } catch {
            return .failure(error)
        }
        guard let tools = Bundle.main.resourceURL?.appendingPathComponent("Tools") else {
            return .failure(DeskError("找不到内置工具目录。"))
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = tools.appendingPathComponent("worker")
            process.arguments = ["--parent", String(pid), tools.appendingPathComponent("ios-sync").path, "list"]
            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return .failure(error)
            }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if let decoded = try? JSONDecoder().decode(DeviceListResponse.self, from: data) {
                if decoded.success {
                    return .success(decoded.devices ?? [])
                }
                if let err = decoded.error, !err.isEmpty {
                    return .failure(DeskError(err))
                }
            }
            if process.terminationStatus != 0 {
                return .failure(DeskError("读取已连接 iOS 设备失败（退出码 \(process.terminationStatus)）。"))
            }
            return .success([])
        }.value
    }
}

private struct DevicePermasignIPABrowser: View {
    let folder: URL
    let revision: Int
    @Binding var selection: DeviceIPASelection?
    let changedSelection: () -> Void
    let additionalFiles: [URL]
    @Binding var statuses: [URL: IPAStatusEntry]
    let resolveModel: (URL) -> C1F2ModelResolution
    let downloads: [DownloadedIPA]
    let profiles: [Profile]
    let changeFolder: () -> Void
    let pickExternal: () -> Void
    let exportSingle: (URL, Core.FileStamp) -> Void
    let trashSingle: (URL, Core.FileStamp?) -> Void
    let disabled: Bool

    @ViewState private var listing: Listing?
    @ViewState private var observedFiles: [URL: IPAFileFact] = [:]
    @ViewState private var retry = 0
    @ViewState private var slowRead = false
    @ViewState private var query = ""
    @ViewState private var filter: DeviceIPAFilter = .eligible
    @AppStorage("ipaListSortOrder") private var sortOrderRaw = IPASortOrder.recent.rawValue
    @AppStorage("compactIPAListRows") private var compactRows = false
    @ObservedObject private var theme = DeskTheme.shared

    private struct Listing { let folder: URL; let result: Result<[URL], Error> }

    private var sortOrder: IPASortOrder {
        IPASortOrder(rawValue: sortOrderRaw) ?? .recent
    }

    var body: some View {
        let selectedURL = selection?.url.standardizedFileURL
        let pinnedList = selectedURL.map { [$0] } ?? []
        let scan = IPAFolderScan(folder: folder, revision: revision &+ retry, additionalFiles: additionalFiles, selection: pinnedList)
        let current = listing?.folder == folder ? listing?.result : nil
        let listedFiles = (try? current?.get()) ?? []
        var seen = Set(listedFiles)
        let external = (additionalFiles + pinnedList).map(\.standardizedFileURL).filter { seen.insert($0).inserted }
        let externalSet = Set(external)
        let allFiles = sortOrder.sort(listedFiles + external, statuses: statuses, observed: observedFiles)
        let visible = allFiles.filter { file in
            if file == selectedURL && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return matches(file) && filter.includes(statuses[file])
        }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "folder").font(.system(size: 14)).foregroundStyle(DeskAppearance.accent)
                Text("IPA 库").font(.system(size: 12, weight: .semibold))
                Text(folder.path).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(folder.path)
                Spacer(minLength: 8)
                Button("更改目录…", action: changeFolder).controlSize(.small).disabled(disabled)
                Button("选择其他 IPA…", action: pickExternal).controlSize(.small).disabled(disabled)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if current == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(slowRead ? "等待系统打开文件夹，请检查访问提示或点「更改目录…」。" : "正在扫描默认文件夹中的 IPA…")
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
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
                    Text(error.localizedDescription).lineLimit(1).help(error.localizedDescription)
                    Button("重试") { slowRead = false; listing = nil; retry &+= 1 }.buttonStyle(.link)
                }
                .font(.system(size: 12)).padding(.horizontal, 14).padding(.bottom, 10)
            }

            if !allFiles.isEmpty {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索应用名、Bundle ID 或文件名", text: $query).textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain).help("清除搜索")
                        }
                    }
                    .font(.system(size: 11))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 8))

                    Picker("筛选", selection: $filter) {
                        ForEach(DeviceIPAFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 268)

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
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(visible, id: \.self) { file in
                                let isSelected = selectedURL == file
                                Button {
                                    selectRow(file, isSelected: isSelected)
                                } label: {
                                    rowView(file, selected: isSelected, external: externalSet.contains(file))
                                }
                                .buttonStyle(.plain)
                                .deskHover()
                                .background(isSelected ? DeskAppearance.accent.opacity(0.11) : .clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(isSelected ? DeskAppearance.accent.opacity(0.32) : .clear, lineWidth: 1)
                                )
                                .disabled(disabled)
                                .contextMenu {
                                    let rowStamp = statuses[file]?.stamp ?? observedFiles[file]?.stamp
                                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                                    if let stamp = rowStamp {
                                        let canExport: Bool = {
                                            switch resolveModel(file) {
                                            case .alreadyC1F2, .model: return true
                                            default: return false
                                            }
                                        }()
                                        Button("仅导出 .c1f2.ipa…") { exportSingle(file, stamp) }
                                            .disabled(disabled || !canExport)
                                    }
                                    Divider()
                                    Button("移到废纸篓…", role: .destructive) { trashSingle(file, rowStamp) }
                                        .disabled(disabled || rowStamp == nil)
                                }
                            }
                        }
                        .padding(8)
                    }
                } else if !allFiles.isEmpty {
                    VStack(spacing: 10) {
                        DeskEmptyState(symbol: "magnifyingglass", title: "当前筛选下没有匹配的 IPA",
                                       message: filter == .eligible ? "默认隐藏了不支持 FairPlay 永签的已解密包，可切换到「全部」查看。" : "调整搜索词或切换筛选条件。")
                        if filter != .all || !query.isEmpty {
                            Button("显示全部 (\(allFiles.count))") { query = ""; filter = .all }
                                .buttonStyle(.link).padding(.bottom, 16)
                        }
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "square.and.arrow.down").font(.system(size: 26, weight: .light))
                            .foregroundStyle(DeskAppearance.accent).frame(width: 54, height: 54)
                            .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
                        Text("将未解密的加密 IPA 或 .c1f2.ipa 拖到这里").font(.system(size: 14, weight: .semibold))
                        Button("选择 IPA…", action: pickExternal).buttonStyle(DeskPrimaryButtonStyle(compact: true)).disabled(disabled)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: 12).strokeBorder(DeskAppearance.accent.opacity(0.25),
                                style: StrokeStyle(lineWidth: 1, dash: [6, 5])))
                    .padding(16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !allFiles.isEmpty {
                Divider()
                HStack(spacing: 10) {
                    Text("共 \(allFiles.count) 份 IPA").font(.system(size: 11)).foregroundStyle(.secondary)
                    if visible.count != allFiles.count {
                        Text("· 显示 \(visible.count) 份").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let sel = selection {
                        let name = statuses[sel.url.standardizedFileURL]?.metadata.name ?? sel.url.lastPathComponent
                        Text("已选：\(name)").font(.system(size: 11, weight: .semibold)).foregroundStyle(DeskAppearance.accent)
                            .lineLimit(1).truncationMode(.middle)
                        Button("取消") { selection = nil }.buttonStyle(.borderless).controlSize(.small).disabled(disabled)
                    } else {
                        Text("单击列表中的 IPA 选择目标包").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
        .deskCard()
        .task(id: scan) {
            let initial = selection
            await scan.run(cache: { statuses },
                           listed: { listing = Listing(folder: folder, result: $0) },
                           apply: { statuses = $0 }, retryUnknown: false,
                           observed: { facts in
                               observedFiles = facts
                               if let initial, selection == initial,
                                  let fact = facts[initial.url.standardizedFileURL],
                                  !initial.stamp.matchesIPA(fact.stamp) {
                                   selection = nil
                                   changedSelection()
                               }
                           })
        }
    }

    private func selectRow(_ file: URL, isSelected: Bool) {
        if isSelected {
            selection = nil
        } else if let stamp = statuses[file]?.stamp ?? observedFiles[file]?.stamp ?? IPAFileFact.read(file).stamp {
            selection = DeviceIPASelection(url: file, stamp: stamp)
        } else {
            changedSelection()
            listing = nil
            retry &+= 1
        }
    }

    private func matches(_ file: URL) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return true }
        let metadata = statuses[file]?.metadata
        return [file.lastPathComponent, metadata?.name ?? "", metadata?.bundleID ?? ""].contains {
            $0.localizedCaseInsensitiveContains(term)
        }
    }

    private func origin(_ file: URL) -> String? {
        guard let entry = statuses[file],
              let source = downloads.first(where: { $0.url.standardizedFileURL == file && $0.matchesDownload(entry.stamp) }),
              let id = source.accountID else { return nil }
        return "下载档案 · " + (profiles.first { $0.id == id }?.name ?? "已删除档案")
    }

    @ViewBuilder
    private func resolutionBadge(for file: URL, entry: IPAStatusEntry?) -> some View {
        if entry == nil {
            Text("读取中…").font(.system(size: 10)).foregroundStyle(.secondary)
        } else {
            switch resolveModel(file) {
            case .alreadyC1F2:
                Label("已是 c1f2 · 可直装", systemImage: "checkmark.seal.fill")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DeskAppearance.accent)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(DeskAppearance.accent.opacity(0.12), in: Capsule())
            case .model(_, _, let profileName):
                Text("可转换 · \(profileName)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DeskAppearance.accent)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(DeskAppearance.accent.opacity(0.09), in: Capsule())
                    .lineLimit(1)
            case .clearNotSupported:
                Text("已解密 · 不支持永签")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.05), in: Capsule())
            case .missingModel:
                Text("缺匹配模型")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.orange.opacity(0.1), in: Capsule())
            }
        }
    }

    private func rowView(_ file: URL, selected: Bool, external: Bool) -> some View {
        let entry = statuses[file]
        let metadata = entry?.metadata
        let iconSize: CGFloat = compactRows ? 22 : 30
        let displayTitle = metadata?.name ?? file.deletingPathExtension().lastPathComponent
        let secondaryParts = [
            metadata?.bundleID.flatMap { $0.isEmpty ? nil : $0 },
            origin(file),
            external ? file.path : file.lastPathComponent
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
                        resolutionBadge(for: file, entry: entry)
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
                resolutionBadge(for: file, entry: entry)
            }
            if let size = metadata?.bytes ?? entry?.stamp.size {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 13))
                .foregroundStyle(selected ? DeskAppearance.accent : Color.secondary.opacity(0.35))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, compactRows ? 5 : 6.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(file.path)
    }
}

extension ContentView {
    func resolveC1F2Model(for file: URL) -> C1F2ModelResolution {
        let canonical = file.standardizedFileURL
        if let entry = ipaStatuses[canonical] {
            if entry.status == .clear {
                return .clearNotSupported
            }
            if entry.metadata.isC1F2Personalized {
                return .alreadyC1F2
            }
            if entry.metadata.selectorScanComplete == true,
               let ids = entry.metadata.selectorIDs, !ids.isEmpty {
                let required = Set(ids)
                let active = store.profiles.filter { $0.deletionPending != true }
                let candidates = active.filter {
                    store.modelCheckStates[$0.id] == .valid &&
                    required.isSubset(of: store.modelSelectors[$0.id] ?? [])
                }
                if let matched = candidates.first(where: { $0.id == store.selected }) ?? candidates.first {
                    let dir = store.root.appendingPathComponent("Models/\(matched.id.uuidString)")
                    return .model(directory: dir, accountID: matched.id, profileName: matched.name)
                }
            }
        }
        if store.canUseSelected, store.modelReady, let dir = store.profileURL, let id = store.selected {
            return .model(directory: dir, accountID: id, profileName: store.selectedProfile?.name ?? "当前账户")
        }
        return .missingModel("尚未找到与此 IPA 许可匹配的账户模型，请先在「账户与模型」导入或初始化对应模型。")
    }

    func selectDeviceIPA(_ url: URL, expected: Core.FileStamp? = nil) {
        let file = url.standardizedFileURL
        guard let stamp = expected ?? IPAFileFact.read(file).stamp else {
            noticeText = "所选 IPA 文件不可用，请重新选择。"
            return
        }
        deviceSelection = DeviceIPASelection(url: file, stamp: stamp)
        let defaultRoot = defaultDownloadFolder.standardizedFileURL
        let inDefaultFolder = file.deletingLastPathComponent().standardizedFileURL == defaultRoot
        let inDownloadHistory = downloadedIPAs.contains { $0.url.standardizedFileURL == file }
        if !inDefaultFolder && !inDownloadHistory {
            var imported = Set(manuallyAddedIPAs)
            if imported.insert(file).inserted {
                manuallyAddedIPAs.append(file)
            }
        }
        refreshIPAReferences()
        Task { @MainActor in
            let scanned = await IPAStatusScanner.read([file], cached: ipaStatuses)
            if let entry = scanned[file] {
                ipaStatuses[file] = entry
            }
        }
    }

    func openInDevicePermasign(_ url: URL, expected: Core.FileStamp? = nil) {
        selectDeviceIPA(url, expected: expected)
        withAnimation(smooth) { page = .device }
        deviceScanner.refresh()
    }

    func acceptDroppedDeviceIPA(_ providers: [NSItemProvider]) -> Bool {
        guard let first = providers.first else { return false }
        _ = first.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            DispatchQueue.main.async {
                guard url.pathExtension.lowercased() == "ipa" else {
                    noticeText = "请拖入 .ipa 格式的应用包。"
                    return
                }
                selectDeviceIPA(url)
            }
        }
        return true
    }

    var c1f2EligibleSelectedIPAs: [URL] {
        inputIPAs.filter { ipaStatuses[$0]?.status != .clear }
    }

    var deviceView: some View {
        let folder = defaultDownloadFolder.standardizedFileURL
        return VStack(alignment: .leading, spacing: 11) {
            deviceCompactBar
            DevicePermasignIPABrowser(
                folder: folder,
                revision: ipaFolderRevision,
                selection: $deviceSelection,
                changedSelection: selectionChangedNotice,
                additionalFiles: ipaLibraryFiles,
                statuses: Binding(get: { ipaStatuses }, set: { entries in
                    if folder == defaultDownloadFolder.standardizedFileURL { ipaStatuses = entries }
                }),
                resolveModel: resolveC1F2Model(for:),
                downloads: downloadedIPAs,
                profiles: store.profiles,
                changeFolder: { chooseDefaultDownloadFolder() },
                pickExternal: { chooseIPA(in: defaultDownloadFolder) { selectDeviceIPA($0) } },
                exportSingle: { file, stamp in
                    convertIPAsToC1F2([file], stamps: [file.standardizedFileURL: stamp], directSave: false)
                },
                trashSingle: trashSingleIPA,
                disabled: runner.busy
            )
            .overlay {
                if draggingDeviceIPA {
                    RoundedRectangle(cornerRadius: 16).fill(DeskAppearance.accent.opacity(0.07))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DeskAppearance.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 4])))
                        .allowsHitTesting(false)
                }
            }
            .animation(smooth, value: draggingDeviceIPA)
            deviceActionFooter
        }
        .padding(.bottom, 16)
        .frame(maxWidth: DeskAppearance.contentWidth, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        .onAppear {
            deviceScanner.refresh()
            store.refreshAllModels()
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $draggingDeviceIPA) { providers in
            acceptDroppedDeviceIPA(providers)
        }
    }

    private var deviceCompactBar: some View {
        HStack(spacing: 12) {
            if let err = deviceScanner.errorMessage {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(err).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            } else if let active = deviceScanner.selectedDevice {
                let syncState = deviceScanner.airFairState(for: active)
                Image(systemName: active.productType.lowercased().contains("ipad") ? "ipad" : "iphone")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(DeskAppearance.accent)
                    .frame(width: 30, height: 30)
                    .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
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
                                    Text(active.name).font(.system(size: 12.5, weight: .semibold))
                                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        } else {
                            Text(active.name).font(.system(size: 12.5, weight: .semibold))
                        }
                        if !active.systemSummary.isEmpty {
                            Text(active.systemSummary).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    if let hint = active.statusHint, !hint.isEmpty, !active.paired {
                        Text(hint).font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(1)
                    } else {
                        Text(active.udid).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                            .textSelection(.enabled).lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if active.paired {
                    let badgeSymbol: String = switch syncState {
                    case .syncedOnDevice: "checkmark.seal.fill"
                    case .unsyncedPreviouslySynced: "arrow.clockwise.circle"
                    case .unsynced: "checkmark.circle"
                    case .unknown: "questionmark.circle"
                    }
                    let badgeColor: Color = switch syncState {
                    case .syncedOnDevice: DeskAppearance.accent
                    case .unsyncedPreviouslySynced: .orange
                    case .unsynced, .unknown: .secondary
                    }
                    Label(syncState.badgeTitle, systemImage: badgeSymbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background((syncState.isConfirmedSynced ? DeskAppearance.accent : (syncState == .unsyncedPreviouslySynced ? Color.orange : Color.primary))
                            .opacity(syncState.isConfirmedSynced || syncState == .unsyncedPreviouslySynced ? 0.1 : 0.045),
                                    in: Capsule())
                        .help(syncState == .unsyncedPreviouslySynced ? "本机曾记录同步过该设备，但当前在设备上未检测到同步标记，建议重新同步授权。" : syncState.badgeTitle)
                } else {
                    Label("待信任配对", systemImage: "lock.iphone")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.orange)
                }

                Button(action: syncSelectedDeviceAirFair) {
                    Label("同步授权", systemImage: "checkmark.seal")
                }
                .controlSize(.small)
                .disabled(runner.busy || !active.paired)
                .help("向第三方 a2-s.3u.com 发送设备 FairPlay 握手信息以同步 c1f2 Keybag 授权")
            } else if !deviceScanner.devices.isEmpty {
                Image(systemName: "iphone.slash")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.orange)
                    .frame(width: 28, height: 28)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text("原选设备“\(deviceScanner.disconnectedDeviceName ?? "已选设备")”已断开")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.orange)
                    Text("为避免误操作其他已连接设备，请手动重新选择目标设备。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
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
                    .frame(width: 28, height: 28)
                    .background(DeskAppearance.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(deviceScanner.hasScanned ? "未检测到已连接的 iPhone 或 iPad" : "正在扫描连接的设备…")
                        .font(.system(size: 12, weight: .medium))
                    Text(deviceScanner.disconnectedDeviceName.map { "“\($0)”已断开连接；未连设备也可在下方直接离线导出 .c1f2.ipa。" }
                         ?? "通过 USB 连接解锁设备后点右侧刷新；未连设备也可在下方直接导出 .c1f2.ipa。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
            }

            if deviceScanner.refreshing {
                ProgressView().controlSize(.small)
            }
            Button {
                deviceScanner.refresh()
            } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 12)).frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("刷新已连接设备")
            .disabled(deviceScanner.refreshing || runner.busy)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .deskCard(cornerRadius: 12)
    }

    private var deviceActionFooter: some View {
        let selectedURL = deviceSelection?.url.standardizedFileURL
        let resolution = selectedURL.map(resolveC1F2Model(for:))
        let canConvert: Bool = {
            guard selectedURL != nil, !runner.busy else { return false }
            switch resolution {
            case .alreadyC1F2, .model: return true
            default: return false
            }
        }()
        let canInstall = canConvert && deviceScanner.selectedDevice?.paired == true
        let isAlreadyC1F2: Bool = {
            if case .alreadyC1F2 = resolution { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Toggle("安装前自动同步 AirFair 授权", isOn: $autoSyncBeforeDeviceInstall)
                    .toggleStyle(.checkbox).font(.system(size: 11)).disabled(runner.busy)
                Toggle("转换时在默认目录保留 .c1f2.ipa 副本", isOn: $keepConvertedC1F2IPA)
                    .toggleStyle(.checkbox).font(.system(size: 11)).disabled(runner.busy)
                Spacer(minLength: 6)
                if case .missingModel = resolution {
                    Text("请先导入匹配此包的账户模型").font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1)
                } else if case .clearNotSupported = resolution {
                    Text("已解密包不支持永签，请选未解密包").font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1)
                }
            }
            if autoSyncBeforeDeviceInstall {
                Label("同步授权会将设备 UDID、FairPlay 证书与 afsync.rq 发送至第三方 a2-s.3u.com（不发送 Apple ID 或本地模型）",
                      systemImage: "info.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 10) {
                Button(action: permasignAndInstallToSelectedDevice) {
                    Label(isAlreadyC1F2
                          ? (autoSyncBeforeDeviceInstall ? "同步授权并安装到设备" : "直接安装到设备")
                          : "永久签名并安装到设备",
                          systemImage: "iphone.and.arrow.forward")
                }
                .buttonStyle(DeskPrimaryButtonStyle(compact: false))
                .disabled(!canInstall)

                Button {
                    if let selectedURL {
                        convertIPAsToC1F2([selectedURL], stamps: deviceSelection.map { [$0.url.standardizedFileURL: $0.stamp] } ?? [:], directSave: false)
                    }
                } label: {
                    Text(isAlreadyC1F2 ? "另存 .c1f2.ipa…" : "仅导出 .c1f2.ipa…")
                }
                .controlSize(.regular)
                .disabled(!canConvert)

                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .deskCard(cornerRadius: 12)
    }

    private func withAirFairPrivacyConsent(confirmTitle: String, perform: @escaping () -> Void) {
        if airfairPrivacyAccepted {
            perform()
            return
        }
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "hand.raised",
            title: "向第三方 3u AirFair 服务发送设备授权请求？",
            subtitle: "接收方：a2-s.3u.com / a1-s.3u.com",
            message: "同步 AirFair Keybag 授权需向第三方 3u 服务发送当前 iOS 设备的握手信息以换取通用 c1f2 授权响应。仅离线导出 .c1f2.ipa 不会发送任何网络请求。",
            highlights: [
                "外发数据：设备 UDID、FairPlay 设备类型与证书、ATC Grappa 握手信息及 afsync.rq(.sig)",
                "本地保护：不会发送 Apple ID 密码、登录会话或本机 FairPlay 模型文件",
                "确认后本机将记住此选择；若不同意可点取消，关闭自动同步或仅导出 .c1f2.ipa"
            ],
            confirmTitle: confirmTitle,
            destructive: false,
            action: {
                airfairPrivacyAccepted = true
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
        let targetUDID = device.udid
        let targetName = device.name
        withAirFairPrivacyConsent(confirmTitle: "同意并同步授权") {
            guard !runner.busy,
                  let active = deviceScanner.selectedDevice,
                  DeviceSelectionTracker.canonicalUDID(active.udid) == DeviceSelectionTracker.canonicalUDID(targetUDID),
                  active.paired else {
                noticeText = "目标设备状态已变化，请重新核对后再试。"
                return
            }
            completionNotice = nil
            let title = "正在同步“\(targetName)”的 3u AirFair 授权"
            runner.launch(tool("ios-sync"), ["sync", "--udid", active.udid], title: title) { ok in
                if ok {
                    deviceScanner.markSynced(active.udid)
                    showCompletion("3u AirFair 授权同步完成", detail: targetName)
                } else {
                    showOperationFailure(title)
                }
                deviceScanner.refresh()
            }
        }
    }

    func convertSelectedDecryptIPAsToC1F2() {
        let eligible = c1f2EligibleSelectedIPAs
        guard !eligible.isEmpty else { return }
        convertIPAsToC1F2(eligible, stamps: selectedIPAs.stamps, directSave: saveProcessedIPAsDirectly)
    }

    func convertIPAsToC1F2(_ inputs: [URL], stamps: [URL: Core.FileStamp], directSave: Bool) {
        guard !runner.busy, let first = inputs.first else { return }
        refreshIPAReferences()

        var modelsByFile: [URL: (dir: URL, accountID: UUID)?] = [:]
        for file in inputs {
            switch resolveC1F2Model(for: file) {
            case .alreadyC1F2:
                modelsByFile[file] = nil
            case .model(let dir, let id, _):
                modelsByFile[file] = (dir, id)
            case .clearNotSupported:
                noticeText = "\(file.lastPathComponent) 是已解密 IPA，不含 FairPlay SINF，无法转换为 c1f2 永久签名。"
                return
            case .missingModel(let reason):
                noticeText = "\(file.lastPathComponent)：\(reason)"
                return
            }
        }

        let batch = inputs.count > 1
        let destinationPlan: Core.SaveDestinationPlan
        if directSave {
            guard let folder = downloadDirectory() else { return }
            destinationPlan = .directory(folder)
        } else if batch {
            let picker = NSOpenPanel()
            picker.directoryURL = defaultDownloadFolder
            picker.canChooseDirectories = true
            picker.canChooseFiles = false
            picker.canCreateDirectories = true
            picker.message = "选择批量转换后的 .c1f2.ipa 保存文件夹。"
            picker.prompt = "选择输出文件夹"
            guard picker.runModal() == .OK, let folder = picker.url else { return }
            destinationPlan = .directory(folder)
        } else {
            let picker = NSSavePanel()
            picker.directoryURL = defaultDownloadFolder
            picker.nameFieldStringValue = C1F2Naming.suggestedFilename(for: first)
            picker.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
            guard picker.runModal() == .OK, let file = picker.url else { return }
            do {
                destinationPlan = try Core.SaveDestinationPlan.captureSingleSave(file, protecting: first)
            } catch let error as DeskError {
                noticeText = error.localizedDescription
                return
            } catch {
                alertText = error.localizedDescription
                return
            }
        }

        Task { @MainActor in
            guard let batchToken = runner.beginBatch("正在转换 c1f2 永久签名") else { return }
            completionNotice = nil
            var completed = 0
            var cancelled = false
            var abandonedSingleSave = false
            var issues: [String] = []
            var outputs: [URL] = []
            defer { ipaBatchPosition = nil; runner.finishBatch(batchToken) }

            for (index, input) in inputs.enumerated() {
                if runner.cancelled { cancelled = true; break }
                if batch { ipaBatchPosition = "\(index + 1)/\(inputs.count)" }
                runner.recordStage("正在准备 \(input.lastPathComponent)")
                do {
                    let fact = await Task.detached(priority: .userInitiated) { IPAFileFact.readable(input) }.value
                    if runner.cancelled { cancelled = true; break }
                    if let expected = stamps[input.standardizedFileURL] ?? stamps[input],
                       !expected.matchesIPA(fact.stamp) {
                        throw DeskError("所选文件已变化或不可读，请核对后重新选择。")
                    }
                    let target: Core.OutputTarget = switch destinationPlan {
                    case .directory(let folder):
                        try C1F2Naming.unusedTarget(for: input, in: folder)
                    case .singleTarget(let captured):
                        captured
                    }
                    let modelEntry = modelsByFile[input] ?? nil
                    let stage = try WorkStage.create(beside: target.url, root: store.root, accountID: modelEntry?.accountID)
                    defer {
                        do { try stage.cleanup() }
                        catch {
                            runner.recordBatchFailure("清理 \(input.lastPathComponent) 临时目录失败", detail: error.localizedDescription)
                            issues.append("\(input.lastPathComponent)：临时目录清理失败。")
                        }
                        runner.finishCompletion()
                    }

                    var arguments = ["convert-ipa-c1f2", "--input", input.path, "--output", stage.ipa.path]
                    if let modelDir = modelEntry?.dir {
                        arguments += ["--model", modelDir.path]
                    }
                    let title = "正在转换 \(input.lastPathComponent)"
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

                    let saved: URL
                    if batch {
                        try await runner.saveFile { try target.commit(stage.ipa, protecting: input) }.get()
                        saved = target.url
                    } else {
                        guard let file = await saveCompletedIPA(stage.ipa, destination: target, protecting: input) else {
                            abandonedSingleSave = true
                            continue
                        }
                        saved = file
                    }
                    completed += 1
                    outputs.append(saved.standardizedFileURL)
                } catch {
                    runner.recordBatchFailure("转换 \(input.lastPathComponent) 失败", detail: error.localizedDescription)
                    issues.append("\(input.lastPathComponent)：\(error.localizedDescription)")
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
                var summary = "已保存 \(completed)/\(inputs.count) 份 c1f2 永久签名 IPA。"
                if cancelled { summary += "\n操作已取消。" }
                if !issues.isEmpty {
                    summary += "\n\n" + issues.prefix(4).joined(separator: "\n\n")
                    if issues.count > 4 { summary += "\n\n另有 \(issues.count - 4) 条问题。" }
                }
                alertText = summary
            } else if abandonedSingleSave {
                runner.title = "已放弃保存结果"
            } else {
                showCompletion(
                    completed == 1 ? "已生成 c1f2 永久签名 IPA" : "已生成 \(completed) 份 c1f2 永久签名 IPA",
                    detail: outputs.count == 1 ? outputs.first?.lastPathComponent : nil,
                    duration: 7,
                    file: outputs.first
                )
            }
        }
    }

    func permasignAndInstallToSelectedDevice() {
        guard !runner.busy else { return }
        guard let device = deviceScanner.selectedDevice, device.paired else {
            noticeText = "请先连接并选择一台已完成信任配对的 iOS 设备。"
            return
        }
        guard let selection = deviceSelection else {
            noticeText = "请先在列表中点击选择一个要安装的 IPA 文件。"
            return
        }
        let input = selection.url.standardizedFileURL
        let expectedStamp = selection.stamp
        let resolution = resolveC1F2Model(for: input)
        let modelInfo: (dir: URL, accountID: UUID)?
        let needsConversion: Bool
        switch resolution {
        case .alreadyC1F2:
            modelInfo = nil
            needsConversion = false
        case .model(let dir, let accountID, _):
            modelInfo = (dir, accountID)
            needsConversion = true
        case .clearNotSupported:
            noticeText = "已解密的 IPA 不含 FairPlay SINF 记录，无法通过 c1f2 永久签名，请选择原始未解密 IPA。"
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
                input: input,
                expectedStamp: expectedStamp,
                modelInfo: modelInfo,
                needsConversion: needsConversion,
                saveFolder: saveFolder,
                runSync: runSync
            )
        }

        if runSync {
            withAirFairPrivacyConsent(confirmTitle: "同意并安装到设备", perform: executeInstall)
        } else {
            executeInstall()
        }
    }

    private func startVerifiedDeviceInstall(
        device: ConnectedIOSDevice,
        deviceName: String,
        input: URL,
        expectedStamp: Core.FileStamp,
        modelInfo: (dir: URL, accountID: UUID)?,
        needsConversion: Bool,
        saveFolder: URL?,
        runSync: Bool
    ) {
        Task { @MainActor in
            guard let batchToken = runner.beginBatch("正在永久签名并安装到 \(deviceName)", tool: "ios-sync") else { return }
            completionNotice = nil
            var savedFile: URL?
            var failureMessage: String?
            defer {
                runner.finishBatch(batchToken)
                deviceScanner.refresh()
            }

            do {
                let fact = await Task.detached(priority: .userInitiated) { IPAFileFact.readable(input) }.value
                guard expectedStamp.matchesIPA(fact.stamp) else {
                    deviceSelection = nil
                    throw DeskError("所选 IPA 已变化或不可读，请重新选择。")
                }

                let stageAnchor = saveFolder?.appendingPathComponent("stage.ipa") ?? store.root.appendingPathComponent("device-install.ipa")
                let stage = try WorkStage.create(beside: stageAnchor, root: store.root, accountID: modelInfo?.accountID)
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
                        alertText = alertText.map { $0 + "\n\n" + cleanupIssue } ?? cleanupIssue
                    }
                }

                // Always upload from the private 0600 snapshot inside stage.directory,
                // never from an externally writable folder path.
                let privateSnapshot = stage.ipa
                if needsConversion {
                    var convArgs = ["convert-ipa-c1f2", "--input", input.path, "--output", privateSnapshot.path]
                    if let dir = modelInfo?.dir {
                        convArgs += ["--model", dir.path]
                    }
                    let converted = await withCheckedContinuation { continuation in
                        runner.launch(tool("unfairplay"), convArgs, title: "正在转换为 c1f2 永久签名", holdsCompletion: true, batchID: batchToken) {
                            continuation.resume(returning: $0)
                        }
                    }
                    if runner.cancelled { return }
                    guard converted else {
                        failureMessage = Core.operationError(title: "转换 c1f2 永久签名", hint: runner.hint, output: runner.output)
                        runner.finishCompletion()
                        alertText = failureMessage
                        return
                    }
                    let postConvertFact = await Task.detached(priority: .userInitiated) { IPAFileFact.read(input) }.value
                    guard expectedStamp.matchesIPA(postConvertFact.stamp) else {
                        deviceSelection = nil
                        throw DeskError("转换期间源 IPA 已变化，已中止安装。")
                    }
                    runner.finishCompletion()

                    if let saveFolder {
                        let target = try C1F2Naming.unusedTarget(for: input, in: saveFolder)
                        let copyTemp = stage.directory.appendingPathComponent("keep.c1f2.ipa")
                        try FileManager.default.copyItem(at: privateSnapshot, to: copyTemp)
                        try await runner.saveFile { try target.commit(copyTemp, protecting: input) }.get()
                        let committed = target.url.standardizedFileURL
                        savedFile = committed
                        if !recentIPAOutputs.contains(committed) {
                            recentIPAOutputs.append(committed)
                        }
                        let scanned = await IPAStatusScanner.read([committed], cached: ipaStatuses)
                        if let entry = scanned[committed] { ipaStatuses[committed] = entry }
                        ipaFolderRevision += 1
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
                var installArgs = ["install", "--udid", device.udid, "--ipa", privateSnapshot.path]
                if runSync {
                    installArgs.append("--sync")
                }
                let installTitle = runSync ? "正在同步授权并安装到“\(deviceName)”" : "正在安装到“\(deviceName)”"
                let installed = await withCheckedContinuation { continuation in
                    runner.launch(tool("ios-sync"), installArgs, title: installTitle, holdsCompletion: true, batchID: batchToken) {
                        continuation.resume(returning: $0)
                    }
                }
                if runner.cancelled { return }
                guard installed else {
                    failureMessage = Core.operationError(title: installTitle, hint: runner.hint, output: runner.output)
                    alertText = failureMessage
                    return
                }
                if runSync {
                    deviceScanner.markSynced(device.udid)
                }
            } catch {
                runner.recordBatchFailure("永久签名与安装未完成", detail: error.localizedDescription)
                failureMessage = error.localizedDescription
                alertText = failureMessage
                return
            }

            refreshIPAReferences()
            let appLabel = ipaStatuses[input]?.metadata.name ?? input.deletingPathExtension().lastPathComponent
            showCompletion(
                "已安装到 \(deviceName)",
                detail: savedFile.map { "\(appLabel) · 已保存 \($0.lastPathComponent)" } ?? appLabel,
                duration: 8,
                file: savedFile
            )
        }
    }
}
