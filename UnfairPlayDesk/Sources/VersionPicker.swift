import SwiftUI
import AppKit

extension ContentView {
    private func selectVersion(_ id: String) {
        if let activeDownload, activeDownload.id == catalog.appID { return }
        if catalog.applyVersion(id) { showVersionEntry = false }
    }

    private var draftValid: Bool {
        let value = versionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || DownloadCatalog.numericID(value)
    }

    private var manualVersion: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("指定版本 ID").font(.headline)
            TextField("输入正整数，留空使用最新版", text: $versionDraft)
                .textFieldStyle(.roundedBorder).focused($searchFocus, equals: .draft)
                .endSearchOnOutsideClick(when: searchFocus == .draft) {
                    if searchFocus == .draft { searchFocus = nil }
                }
                .onSubmit { if draftValid { selectVersion(versionDraft) } }
            if !draftValid {
                Label("版本 ID 应为正整数，原选择已保留。", systemImage: "exclamationmark.circle")
                    .font(.system(size: 12)).foregroundStyle(.orange)
            }
            HStack {
                Button("恢复原选择") { versionDraft = catalog.selectedVersion }
                    .buttonStyle(.link).disabled(versionDraft == catalog.selectedVersion)
                Spacer()
                Button("取消") { showVersionEntry = false }.keyboardShortcut(.cancelAction)
                Button("应用") { selectVersion(versionDraft) }
                    .keyboardShortcut(.defaultAction).disabled(!draftValid)
            }
        }.padding(18).frame(width: 320).onAppear { searchFocus = .draft }
    }

    private func versionTools(_ rows: [CatalogHistoryVersion], locked: Bool) -> some View {
        HStack(spacing: 10) {
            Text("版本记录").font(.system(size: 13, weight: .semibold))
            if catalog.versionsLoaded {
                Text("\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("版本号或 ID", text: $versionFilter)
                    .textFieldStyle(.plain).focused($searchFocus, equals: .filter)
                    .onSubmit {
                        guard !locked, !rows.isEmpty else { return }
                        if let choice = catalog.submittedVersion(in: rows) { selectVersion(choice) }
                        searchFocus = .versions
                    }
                if !versionFilter.isEmpty {
                    Button { versionFilter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除筛选")
                }
            }.frame(minWidth: 100, maxWidth: 195).padding(.horizontal, 9).frame(height: 27)
                .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(searchFocus == .filter ? DeskAppearance.accent : .clear).allowsHitTesting(false))
                .endSearchOnOutsideClick(when: searchFocus == .filter) {
                    if searchFocus == .filter { searchFocus = nil }
                }
            Picker("版本来源", selection: $catalog.source) {
                ForEach(VersionSource.allCases) { Text($0.rawValue).tag($0) }
            }.labelsHidden().fixedSize().controlSize(.small).disabled(locked)
            Button(action: loadVersions) { Image(systemName: "arrow.clockwise").frame(width: 22, height: 24) }
                .buttonStyle(.plain).help("刷新版本记录").accessibilityLabel("刷新版本记录")
                .disabled(catalog.busy || locked)
            Button { compactVersions.toggle() } label: {
                Image(systemName: compactVersions ? "list.bullet" : "list.bullet.indent").frame(width: 22, height: 24)
            }.buttonStyle(.plain).help(compactVersions ? "使用宽松行距" : "使用紧凑行距")
                .accessibilityLabel(compactVersions ? "使用宽松行距" : "使用紧凑行距")
        }.padding(.horizontal, 16).padding(.vertical, 11)
    }

    func versionList(_ id: String, app: CatalogApp?) -> some View {
        let rows = catalog.filteredVersions(versionFilter)
        let locked = activeDownload?.id == id
        return VStack(alignment: .leading, spacing: 0) {
            versionTools(rows, locked: locked)
            if let error = catalog.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(2).help(error).padding(.horizontal, 16).padding(.bottom, 8)
            }
            HStack {
                Button { selectVersion("") } label: {
                    Label("自动选择最新版", systemImage: catalog.selectedVersion.isEmpty ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(catalog.selectedVersion.isEmpty ? DeskAppearance.accent : Color.secondary)
                }.buttonStyle(.plain).disabled(locked)
                if let version = app?.version { Text(version).foregroundStyle(.secondary) }
                Spacer()
                Button("指定版本 ID…") {
                    versionDraft = catalog.selectedVersion
                    showVersionEntry = true
                }.buttonStyle(.link).disabled(locked)
                    .popover(isPresented: $showVersionEntry, arrowEdge: .bottom) { manualVersion }
            }.padding(.horizontal, 18).padding(.bottom, 11)
            if !catalog.selectedVersion.isEmpty && !rows.contains(where: { $0.id == catalog.selectedVersion }) {
                let recorded = catalog.versions.contains { $0.id == catalog.selectedVersion }
                HStack {
                    Text(recorded ? "已选版本不在筛选结果中" : (catalog.busy ? "正在核对已选 ID…" : "当前来源未列出已选 ID，仍保留原选择"))
                    if recorded {
                        Button("定位已选") { versionFilter = ""; searchFocus = .versions }
                            .buttonStyle(.link)
                    }
                }.font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.horizontal, 18).padding(.bottom, 8)
            }
            Divider()
            HStack(spacing: 8) {
                Text("固定版本").frame(maxWidth: .infinity, alignment: .leading)
                Text("记录日期").frame(width: 106, alignment: .leading)
                Text("版本 ID").frame(width: 122, alignment: .trailing)
            }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 20).frame(height: 28).background(DeskAppearance.background.opacity(0.55))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(rows) { record in
                            versionRow(record).id(record.id).disabled(locked)
                        }
                        if rows.isEmpty && !catalog.busy && catalog.error == nil {
                            Text(versionFilter.isEmpty ? "暂无版本记录，可切换来源或指定版本 ID。" : "没有匹配的版本")
                                .foregroundStyle(.secondary).padding(18)
                        }
                    }.padding(.horizontal, 7).padding(.vertical, 4)
                }.frame(maxHeight: .infinity)
                    .focusable().focusEffectDisabled().focused($searchFocus, equals: .versions)
                    .onChange(of: versionFilter) {
                        if versionFilter.isEmpty, !catalog.selectedVersion.isEmpty {
                            proxy.scrollTo(catalog.selectedVersion, anchor: .center)
                        } else if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                    .onChange(of: catalog.selectedVersion) {
                        if !catalog.selectedVersion.isEmpty { proxy.scrollTo(catalog.selectedVersion) }
                    }
            }
        }.deskCard().frame(maxHeight: .infinity)
            .onKeyPress(.downArrow) { moveVersion(1, rows: rows, locked: locked) }
            .onKeyPress(.upArrow) { moveVersion(-1, rows: rows, locked: locked) }
    }

    private func moveVersion(_ delta: Int, rows: [CatalogHistoryVersion], locked: Bool) -> KeyPress.Result {
        guard !locked, !rows.isEmpty, searchFocus == .versions || searchFocus == .filter else { return .ignored }
        let current = rows.firstIndex { $0.id == catalog.selectedVersion } ?? (delta > 0 ? -1 : rows.count)
        selectVersion(rows[min(rows.count - 1, max(0, current + delta))].id)
        searchFocus = .versions
        return .handled
    }

    private func versionRow(_ row: CatalogHistoryVersion) -> some View {
        let selected = catalog.selectedVersion == row.id
        return Button {
            selectVersion(row.id)
            searchFocus = .versions
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? DeskAppearance.accent : Color.secondary.opacity(0.5)).frame(width: 16)
                Text(catalog.details[row.id]?.displayVersion ?? row.version)
                    .fontWeight(selected ? .semibold : .regular).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text(row.date.isEmpty ? "—" : String(row.date.prefix(10)))
                    .foregroundStyle(.secondary).frame(width: 106, alignment: .leading)
                Text(row.id).monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                    .frame(width: 122, alignment: .trailing)
            }.font(.system(size: 12)).padding(.horizontal, 13).frame(height: compactVersions ? 30 : 40)
                .background(selected ? DeskAppearance.accent.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).deskHover().accessibilityAddTraits(selected ? .isSelected : [])
    }

    func downloadBar(_ id: String, app: CatalogApp?) -> some View {
        let job = activeDownload.flatMap { $0.id == id ? $0 : nil }
        let selected = job?.versionID ?? catalog.selectedVersion
        let version = job?.version ?? catalog.details[selected]?.displayVersion ??
            catalog.versions.first(where: { $0.id == selected })?.version
        let folder = job?.directory ?? defaultDownloadFolder
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(selected.isEmpty ? "最新版 \(job?.version == "最新版" ? "" : (job?.version ?? app?.version ?? ""))" : (version ?? "指定版本"))
                            .fontWeight(.semibold).lineLimit(1)
                        if !selected.isEmpty {
                            Text("ID \(selected)").foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                            if catalog.details[selected] == nil && canDownload && job == nil {
                                Button("读取信息", action: loadVersionMetadata).buttonStyle(.link).disabled(runner.busy)
                            }
                        }
                    }
                    HStack(spacing: 10) {
                        Toggle("直接保存", isOn: $saveIPAsDirectly).disabled(runner.busy)
                            .help("下载时直接保存到默认文件夹，同名文件追加序号")
                        Toggle("不再更新", isOn: $preventAppStoreUpdates)
                            .disabled(runner.busy || catalog.purchaseStatus(for: id, accountID: store.selected) == .unowned)
                            .help("保存时移除 IPA 的 App Store 更新识别元数据")
                        Divider().frame(height: 12)
                        if saveIPAsDirectly || job != nil {
                            Button { chooseDefaultDownloadFolder() } label: {
                                Label(folder.lastPathComponent, systemImage: "folder")
                                    .lineLimit(1).truncationMode(.middle)
                            }.buttonStyle(.link).help("保存到 \(folder.path)，点击更改").disabled(runner.busy)
                        } else { Text("下载前选择位置").foregroundStyle(.secondary) }
                    }.toggleStyle(.checkbox).controlSize(.small)
                    if let warning = catalog.metadataError {
                        Text(warning).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2).help(warning)
                    }
                }
                Spacer(minLength: 0)
                downloadAction(id, app: app)
            }
            if job == nil,
               let account = store.selectedProfile,
               let accountCountry = StorefrontRegions.country(forStoreFront: account.storeFront),
               accountCountry != catalog.country {
                let browseName = StorefrontRegions.name(for: catalog.country)
                let accountRegionName = StorefrontRegions.name(for: accountCountry)
                let matchingAccount = store.profiles.first {
                    $0.id != account.id && !$0.isDeletingInProgress && $0.appleID != nil && $0.loginCleared != true
                        && StorefrontRegions.country(forStoreFront: $0.storeFront) == catalog.country
                }
                StoreRegionNotice(
                    browse: browseName, account: accountRegionName,
                    matchingName: matchingAccount?.name,
                    switchAccount: { if let matchingAccount { store.selected = matchingAccount.id } },
                    switchStore: { catalog.selectCountry(accountCountry) }
                )
                .disabled(runner.busy)
            }
        }.padding(.horizontal, 16).padding(.vertical, 13).deskCard(cornerRadius: 13)
    }

    @ViewBuilder private func downloadAction(_ id: String, app: CatalogApp?) -> some View {
        let loadingName = catalog.isWaitingForAppName(id)
        if loadingName && catalog.appLookupFailed {
            Button("重试读取应用信息") { appLookupRetry &+= 1 }
                .help("上次查询未成功，请检查网络后重试")
        } else if sessionCheckPending {
            ProgressView("正在核对会话…").controlSize(.small)
        } else if sessionCheckFailed {
            Button("重新检查会话") { refreshSessions(showNotice: true) }.disabled(runner.busy)
        } else if !canDownload, let account = store.selectedProfile, store.canUseSelected {
            Button(needsSelectedLogin ? "重新登录" : "继续登录") { login(account) }
                .buttonStyle(DeskPrimaryButtonStyle()).controlSize(.large)
                .disabled(runner.busy || !store.canUseSelected)
        } else if !canDownload {
            Button("前往账户") { page = .account }.buttonStyle(DeskPrimaryButtonStyle())
        } else if let price = app?.priceText, catalog.purchaseStatus(for: id, accountID: store.selected) == .unowned {
            Button {
                if let url = URL(string: "https://apps.apple.com/\(catalog.country.lowercased())/app/id\(id)") {
                    if NSWorkspace.shared.open(url) { purchasePageTarget = (store.selected, id) }
                }
            } label: {
                Label("在 App Store 查看 · \(price)", systemImage: "arrow.up.right")
            }.buttonStyle(DeskPrimaryButtonStyle()).controlSize(.large)
                .help("打开 App Store 商品页")
        } else {
            Button(action: download) {
                if runner.busy, activeDownload?.id == id {
                    Text(runner.downloadActionLabel)
                        .monospacedDigit().frame(minWidth: 95)
                } else if runner.busy {
                    Text("其他任务进行中")
                } else if loadingName {
                    Text("正在读取应用信息…")
                } else {
                    Label("下载 IPA", systemImage: "arrow.down").frame(minWidth: 95)
                }
            }.buttonStyle(DeskPrimaryButtonStyle()).controlSize(.large)
                .disabled(runner.busy || !canDownload || !catalog.validVersion || loadingName)
                .help(runner.busy ? "请等待当前任务完成" : (loadingName ? "正在获取应用名称" : "从 Apple 下载 IPA"))
        }
    }
}

// The region mismatch gets the full width of the footer. Only a long account
// name may truncate, never either region or the action for returning to it.
struct StoreRegionNotice: View {
    let browse: String
    let account: String
    let matchingName: String?
    let switchAccount: () -> Void
    let switchStore: () -> Void

    private var regions: some View {
        Label("浏览\(browse) · 账户\(account)", systemImage: "globe")
            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if let matchingName {
                Button(action: switchAccount) {
                    Text("切换到“\(matchingName)”").lineLimit(1).truncationMode(.middle)
                }
                .help("切换到“\(matchingName)”")
            }
            Button("切回\(account)商店", action: switchStore).fixedSize()
        }
        .buttonStyle(.link)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { regions; actions }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 5) { regions; actions }
        }
        .font(.system(size: 11))
    }
}
