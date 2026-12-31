import SwiftUI
import AppKit

extension ContentView {
    func focusSearch() {
        DispatchQueue.main.async { searchFocus = showAppDetails ? .filter : .query }
    }

    var downloadView: some View {
        ZStack {
            if showAppDetails, let id = Core.appID(appLink) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Button(action: returnToSearch) { Label("搜索结果", systemImage: "chevron.left") }
                            .buttonStyle(.plain).foregroundStyle(DeskAppearance.accent)
                            .keyboardShortcut("[", modifiers: .command)
                        Spacer()
                        if catalog.busy { ProgressView().controlSize(.small) }
                        downloadsButton(compact: true)
                    }.font(.system(size: 12))
                    versionBrowser(id)
                }.transition(reduceMotion ? .identity : .opacity.combined(with: .offset(x: 24)))
            } else {
                searchPage.transition(reduceMotion ? .identity : .opacity.combined(with: .offset(x: -18)))
            }
        }
        .animation(smooth, value: showAppDetails)
        .clipped().padding(.bottom, 20)
        .frame(maxWidth: DeskAppearance.contentWidth, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        .background {
            Button("查找", action: focusSearch).keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0).clipped().accessibilityHidden(true)
        }
        .onChange(of: catalog.source) {
            guard showAppDetails else { return }
            catalog.versions = []; catalog.versionsLoaded = false
            loadVersions()
        }
        .onAppear { syncAccountRegion(); resumeCatalog() }
        .onDisappear { catalog.cancel(); showVersionEntry = false }
    }

    private var editingQuery: Bool {
        query.editing
    }

    private var searchPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                catalogSearchBar
                downloadsButton(compact: false)
            }
            if editingQuery {
                DeskEmptyState(symbol: "magnifyingglass", title: "搜索 App Store", message: "按回车搜索当前关键词。")
            } else if let error = catalog.error {
                DeskEmptyState(symbol: "wifi.exclamationmark", title: "暂时无法搜索", message: error)
                Button("重新搜索", action: searchApps).frame(maxWidth: .infinity)
            } else if catalog.busy {
                ProgressView("正在搜索 \(query.submitted)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if catalog.apps.isEmpty {
                VStack(spacing: 10) {
                    DeskEmptyState(symbol: catalog.searched ? "magnifyingglass" : "square.grid.2x2",
                                   title: catalog.searched ? "没有找到应用" : "搜索 App Store",
                                   message: catalog.searched ? "试试其他关键词或商店地区。" : "按 ⌘F 开始搜索，无需登录即可浏览版本记录。")
                    if let id = Core.appID(query.draft) {
                        Button("直接使用 App ID \(id)") { openCatalogApp(id) }.buttonStyle(.borderless).padding(.bottom, 30)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { catalogResults }
        }
        .onKeyPress(.downArrow) { moveResult(1) }
        .onKeyPress(.upArrow) { moveResult(-1) }
        .onKeyPress(.return) {
            guard !editingQuery, searchFocus == .results else { return .ignored }
            guard let id = resultFocusID, catalog.apps.contains(where: { $0.id == id }) else { return .handled }
            openCatalogApp(String(id))
            return .handled
        }
    }

    private func moveResult(_ delta: Int) -> KeyPress.Result {
        guard !editingQuery, !catalog.apps.isEmpty, searchFocus == .query || searchFocus == .results else { return .ignored }
        let current = catalog.apps.firstIndex { $0.id == resultFocusID } ?? (delta > 0 ? -1 : catalog.apps.count)
        resultFocusID = catalog.apps[min(catalog.apps.count - 1, max(0, current + delta))].id
        searchFocus = .results
        return .handled
    }

    private func editSearch(_ value: String) {
        query.edit(value)
        if query.term.isEmpty {
            resultFocusID = nil
            resultScrollID = nil
            catalog.clearSearchResults()
        }
    }

    private var catalogSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .light)).foregroundStyle(.secondary)
            TextField("名称、Bundle ID、ID 或链接", text: Binding(get: { query.draft }, set: { editSearch($0) }))
                .textFieldStyle(.plain).font(.system(size: 13)).focused($searchFocus, equals: .query)
                .endSearchOnOutsideClick(when: searchFocus == .query) {
                    if searchFocus == .query { searchFocus = nil }
                }
                .onSubmit(searchApps)
                .layoutPriority(1).accessibilityLabel("搜索应用")
            if !query.draft.isEmpty {
                Button {
                    editSearch("")
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("清除搜索内容").accessibilityLabel("清除搜索内容")
            }
            SearchRegionPicker(country: catalog.country, select: catalog.selectCountry)
            if catalog.busy && !editingQuery {
                ProgressView().controlSize(.mini)
                Button("取消") { query.submitted = ""; catalog.cancel() }.buttonStyle(.borderless)
            } else {
                Button("搜索", action: searchApps).buttonStyle(DeskPrimaryButtonStyle(compact: true)).fixedSize()
                    .disabled(query.term.isEmpty)
            }
        }.padding(.horizontal, 12).frame(height: 42).deskCard(cornerRadius: 12)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(searchFocus == .query ? DeskAppearance.accent.opacity(0.55) : .clear, lineWidth: 1.5).allowsHitTesting(false))
    }
    private func downloadsButton(compact: Bool) -> some View {
        Button {
            refreshIPAReferences()
            showDownloads.toggle()
        } label: {
            Image(systemName: "tray.and.arrow.down").font(.system(size: compact ? 14 : 16, weight: .medium))
                .foregroundStyle(compact ? Color.secondary : DeskAppearance.accent)
                .frame(width: compact ? 30 : 42, height: compact ? 28 : 40)
                .background {
                    if !compact {
                        RoundedRectangle(cornerRadius: 12).fill(DeskAppearance.surface)
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.035)))
                    }
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .help("查看已下载 IPA").accessibilityLabel("已下载 IPA")
            .popover(isPresented: $showDownloads, arrowEdge: .bottom) { downloadsPopover }
    }
    var verifiedDownloads: [DownloadedIPA] {
        downloadedIPAs.filter { $0.issue(in: references.facts) == nil }
    }

    private var downloadsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("已下载 IPA").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button {
                    showDownloads = false
                    chooseDefaultDownloadFolder()
                } label: {
                    Image(systemName: "gearshape").font(.system(size: 13))
                }.buttonStyle(.plain).help("更改默认下载文件夹").accessibilityLabel("更改默认下载文件夹")
                Button {
                    showDownloads = false
                    if let folder = downloadDirectory() { NSWorkspace.shared.open(folder) }
                } label: {
                    Image(systemName: "folder").font(.system(size: 13))
                }.buttonStyle(.plain).help("打开默认下载文件夹").accessibilityLabel("打开默认下载文件夹")
                if !downloadedIPAs.isEmpty {
                    Menu {
                        Button("仅清除下载记录…", action: clearDownloadHistory)
                        Divider()
                        Button("将已核对的 \(verifiedDownloads.count) 个文件移到废纸篓…", role: .destructive) {
                            confirmTrashDownloads()
                        }.disabled(verifiedDownloads.isEmpty)
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(runner.busy || !store.canEditDownloads).accessibilityLabel("管理下载记录")
                }
            }
            Label(defaultDownloadFolder.path, systemImage: "folder")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help("默认下载文件夹：\(defaultDownloadFolder.path)")
            if !store.storageReady {
                Text("当前实例只能查看下载记录。").font(.caption).foregroundStyle(.secondary)
            } else if store.downloadHistory.unreadable {
                Text("下载记录无法读取。原始数据已保留，重建前不会写入新记录。")
                    .font(.caption).foregroundStyle(.orange)
                Button("备份并重建列表…", action: rebuildDownloads).disabled(runner.busy)
            } else if store.downloadHistory.skipped > 0 {
                Text("已跳过 \(store.downloadHistory.skipped) 条损坏记录。下次保存前将备份原始数据。")
                    .font(.caption).foregroundStyle(.orange)
            } else if let notice = store.downloadRecoveryNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if downloadedIPAs.isEmpty {
                if !store.downloadHistory.unreadable {
                    Text("暂无下载记录")
                        .font(.caption).foregroundStyle(.secondary).padding(.vertical, 12)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(downloadedIPAs) { entry in
                            historyRow(entry)
                            if entry.id != downloadedIPAs.last?.id { Divider().padding(.leading, 33) }
                        }
                    }
                }.frame(height: min(CGFloat(downloadedIPAs.count) * 58, 290))
            }
        }.padding(16).frame(width: 426)
            .onDisappear {
                // Let the popover finish dismissing before presenting a sheet on its window.
                guard let item = pendingDownloadShare else { return }
                pendingDownloadShare = nil
                let account = store.selected
                DispatchQueue.main.async {
                    guard !showDownloads, !runner.busy, lanItem == nil, page == .download,
                          store.selected == account else { return }
                    lanItem = item
                }
            }
    }
    private func historyRow(_ entry: DownloadedIPA) -> some View {
        let issue = entry.issue(in: references.facts)
        return HStack(spacing: 8) {
            Button {
                withVerifiedFile(entry) { url, _ in NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: issue == nil ? "doc.zipper" : "exclamationmark.triangle")
                        .foregroundStyle(issue == nil ? DeskAppearance.accent : Color.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(issue == nil ? entry.appName : entry.url.lastPathComponent)
                            .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(issue ?? entry.url.lastPathComponent).font(.system(size: 11))
                            .foregroundStyle(issue == nil ? Color.secondary : Color.orange)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }.padding(.vertical, 9).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(issue != nil).help(entry.url.path)
            Button {
                withVerifiedFile(entry) { url, stamp in
                    guard !runner.busy, lanItem == nil else { return }
                    pendingDownloadShare = LANItem(url: url, stamp: stamp)
                    showDownloads = false
                }
            } label: { Image(systemName: "qrcode").frame(width: 24, height: 28) }
            .buttonStyle(.plain).help("一键安装…").accessibilityLabel("一键安装")
            .disabled(issue != nil || runner.busy)
            Button {
                withVerifiedFile(entry) { url, _ in
                    showDownloads = false
                    guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: [url]) else {
                        noticeText = "AirDrop 当前不可用。"
                        return
                    }
                    service.perform(withItems: [url])
                }
            } label: { Image(systemName: "square.and.arrow.up").frame(width: 24, height: 28) }
                .buttonStyle(.plain).help("通过 AirDrop 发送").accessibilityLabel("通过 AirDrop 发送").disabled(issue != nil)
            Button(role: .destructive) {
                confirmTrashDownloads(only: entry)
            } label: {
                Image(systemName: "trash").frame(width: 24, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("移到废纸篓…").accessibilityLabel("移到废纸篓")
            .disabled(issue != nil || runner.busy || !store.canEditDownloads)
        }.padding(.horizontal, 6)
        .contextMenu {
            Button("去解密") { openDownloaded(entry) }.disabled(issue != nil || runner.busy)
            Button("安装到设备…") { openDownloadedInDevice(entry) }.disabled(issue != nil || runner.busy)
            Button("用于初始化模型") {
                chooseDownloadedSetupIPA(entry, fromDownloads: true)
            }.disabled(issue != nil || runner.busy || !store.canUseSelected)
            if issue != nil {
                Divider()
                Button("重新核对") { refreshIPAReferences() }
                if let stamp = references.facts[entry.url.standardizedFileURL]?.stamp {
                    Button("确认当前位置的文件…") { confirmReplacement(entry, stamp: stamp) }
                        .disabled(runner.busy || !store.canEditDownloads)
                }
            }
        }
    }

    private func confirmReplacement(_ entry: DownloadedIPA, stamp: Core.FileStamp) {
        showDownloads = false
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "doc.badge.gearshape",
            title: "将当前位置的文件作为新记录？",
            subtitle: entry.url.lastPathComponent,
            message: "原记录绑定的应用名称、版本号和下载账户关联将被清除，磁盘上的文件本身不会被修改。",
            highlights: [entry.url.path],
            confirmTitle: "确认当前文件",
            destructive: false,
            action: {
                Task { @MainActor in
                    let replacement = await Task.detached(priority: .userInitiated) {
                        DownloadedIPA(url: entry.url, appName: entry.url.lastPathComponent, stamp: stamp)
                    }.value
                    guard await replacement.check() == nil, !runner.busy, store.canEditDownloads else {
                        noticeText = "文件或记录发生变化，请重新核对。"; refreshIPAReferences(); return
                    }
                    store.updateDownloads { rows in
                        guard let index = rows.firstIndex(where: { $0.identity == entry.identity }) else {
                            noticeText = "下载记录已变化，请重新核对。"; return
                        }
                        rows[index] = replacement
                    }
                    refreshIPAReferences()
                }
            }
        )
    }

    func withVerifiedFile(_ entry: DownloadedIPA, action: @escaping (URL, Core.FileStamp) -> Void) {
        guard showDownloads, page == .download else { return }
        let account = store.selected
        let request = fileActions.begin(.download)
        Task { @MainActor in
            let verified = await entry.verifiedFile()
            guard fileActions.finish(request), page == .download, showDownloads, store.selected == account,
                  downloadedIPAs.contains(where: { $0.identity == entry.identity }) else { return }
            guard let stamp = verified.stamp else {
                showDownloads = false
                let issue = verified.issue ?? "暂时无法核对文件"
                noticeText = "\(issue)，已停止操作。"
                refreshIPAReferences()
                return
            }
            action(entry.url, stamp)
        }
    }

    func openDownloadedInDevice(_ entry: DownloadedIPA) {
        withVerifiedFile(entry) { url, stamp in
            guard !runner.busy else { return }
            // Keep the verified identity and the navigation in the same main-actor turn.
            showDownloads = false
            applyDeviceSelection(url.standardizedFileURL, stamp: stamp)
            page = .device
        }
    }

    func openDownloaded(_ entry: DownloadedIPA) {
        withVerifiedFile(entry) { url, stamp in
            guard !runner.busy else { return }
            showDownloads = false
            // A deliberate handoff selects just this file. Keep already requested imports
            // in the library without changing the new selection when they finish.
            imports.keepInLibraryOnly()
            selectedIPAs = IPASelection()
            selectedIPAs.add(url, stamp: stamp)
            page = .decrypt
        }
    }

    private func rebuildDownloads() {
        guard !runner.busy, store.storageReady, store.downloadHistory.unreadable else { return }
        showDownloads = false
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "clock.arrow.circlepath", title: "备份并重建下载列表？", subtitle: nil,
            message: "将无法读取的原始记录备份到本机应用偏好设置，再创建空列表。磁盘上的 IPA 文件保持原样。",
            highlights: [], confirmTitle: "备份并重建", destructive: false,
            action: { store.updateDownloads(rebuild: true) { _ in } }
        )
    }

    private func clearDownloadHistory() {
        guard !runner.busy, store.canEditDownloads else { return }
        showDownloads = false
        let confirmed = Set(downloadedIPAs.map(\.identity))
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "clock.arrow.circlepath",
            title: "清除 \(confirmed.count) 条下载记录？",
            subtitle: nil,
            message: "仅清空右上角「已下载 IPA」列表中的历史记录，磁盘上的所有 IPA 文件均保留在原位置。",
            highlights: [],
            confirmTitle: "仅清除记录",
            destructive: true,
            action: {
                store.updateDownloads { rows in rows.removeAll { confirmed.contains($0.identity) } }
            }
        )
    }

    func confirmTrashDownloads(only item: DownloadedIPA? = nil) {
        guard !runner.busy, store.canEditDownloads, trashRequest == nil else { return }
        fileActions.cancel()
        refreshIPAReferences()
        let entries = verifiedDownloads.filter { item == nil || ($0.id == item?.id && $0.stamp == item?.stamp) }
        // Pin the complete current stamp before showing the confirmation.
        // Recheck the confirmed files before starting the batch.
        let expected = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry.verifiedStamp(in: references.facts).map { (entry.id, $0) }
        })
        guard !entries.isEmpty else { return }
        showDownloads = false
        let skipped = (item == nil && entries.count < downloadedIPAs.count) ? (downloadedIPAs.count - entries.count) : 0
        let fallbacks = Dictionary(uniqueKeysWithValues: entries.map { entry in
            (entry.url.standardizedFileURL, (name: entry.appName, version: entry.version))
        })
        trashRequest = makeTrashRequest(
            files: entries.map(\.url),
            expected: expected,
            requiredSelection: nil,
            skippedCount: skipped,
            downloads: Set(entries.map(\.identity)),
            fallbackNames: fallbacks
        )
    }
    private var catalogResults: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("搜索结果").font(.system(size: 12, weight: .medium))
                Text("\(catalog.apps.count) 个应用").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(catalog.apps) { app in
                            Button { openCatalogApp(String(app.id)) } label: {
                                HStack(spacing: 16) {
                                    catalogIcon(app, size: 42)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(app.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                                        let subParts = [
                                            app.artist.flatMap { $0.isEmpty ? nil : $0 },
                                            app.bundleID.isEmpty || app.bundleID == app.artist ? nil : app.bundleID
                                        ].compactMap { $0 }
                                        Text(subParts.joined(separator: " · "))
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 12)
                                    VStack(alignment: .trailing, spacing: 4) {
                                        HStack(spacing: 8) {
                                            if let version = app.version { Text(version) }
                                            if let price = app.priceText { Text(price).foregroundStyle(DeskAppearance.accent) }
                                        }
                                        if let size = app.sizeText { Text(size).monospacedDigit() }
                                    }.font(.caption).foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium)).foregroundStyle(.tertiary)
                                }.padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .background(searchFocus == .results && resultFocusID == app.id ? DeskAppearance.accent.opacity(0.12) : .clear)
                                .deskHover().id(app.id)
                                .contextMenu {
                                    Button("复制 Bundle ID (\(app.bundleID))") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(app.bundleID, forType: .string)
                                    }
                                    Button("复制 App ID (\(String(app.id)))") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(String(app.id), forType: .string)
                                    }
                                }
                            if app.id != catalog.apps.last?.id { Divider().padding(.leading, 82).padding(.trailing, 18) }
                        }
                    }.scrollTargetLayout().deskCard()
                }.scrollPosition(id: $resultScrollID)
                    .focusable().focusEffectDisabled().focused($searchFocus, equals: .results)
                    .onAppear {
                        // During a region change the old scroll view disappears. Wait for the
                        // replacement to join the focus chain before assigning keyboard focus.
                        DispatchQueue.main.async {
                            guard catalog.searched, !catalog.apps.isEmpty, !editingQuery, !query.submitted.isEmpty,
                                  page == .download, !showAppDetails, !showDownloads, searchFocus == nil else { return }
                            searchFocus = .results
                        }
                    }
                    .onChange(of: resultFocusID) {
                        if let id = resultFocusID { proxy.scrollTo(id) }
                    }
            }
        }.frame(maxHeight: .infinity)
    }
    private func catalogIcon(_ app: CatalogApp?, size: CGFloat) -> some View {
        AsyncImage(url: app?.artwork) { image in image.resizable().scaledToFit() } placeholder: {
            RoundedRectangle(cornerRadius: 12).fill(DeskAppearance.accent.opacity(0.07))
                .overlay(Image(systemName: "app").font(.system(size: size * 0.45, weight: .light)).foregroundStyle(DeskAppearance.accent))
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.22))
    }
    private func openCatalogApp(_ id: String) {
        resultFocusID = Int64(id)
        versionFilter = ""; versionDraft = ""; searchFocus = nil
        appLink = id; catalog.selectApp(id); showAppDetails = true; showVersionEntry = false
        preventAppStoreUpdates = false
        if let job = activeDownload, job.id == id {
            catalog.selectedVersion = job.versionID; preventAppStoreUpdates = job.noUpdate
        }
        loadVersions()
    }
    func versionBrowser(_ id: String) -> some View {
        let app = catalog.app(for: id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                catalogIcon(app, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app?.name ?? "App ID \(id)").font(.system(size: 18, weight: .medium)).lineLimit(2)
                    Text(app?.artist ?? "从 Apple 获取所选版本")
                        .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    if let bundleID = app?.bundleID {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(bundleID, forType: .string)
                        } label: {
                            HStack(spacing: 5) {
                                Text(bundleID).lineLimit(1).truncationMode(.middle)
                                Image(systemName: "doc.on.doc").font(.system(size: 9))
                            }
                        }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                            .help("复制 Bundle ID").accessibilityLabel("复制 Bundle ID \(bundleID)")
                    }
                }
                Spacer(minLength: 0)
                if let price = app?.priceText {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(price).font(.system(size: 13, weight: .medium)).monospacedDigit()
                        if let status = catalog.purchaseStatus(for: id, accountID: store.selected) {
                            Text(status.text).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let size = app?.sizeText {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(size).font(.system(size: 13, weight: .medium)).monospacedDigit()
                        Text("最新版大小").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(.vertical, 4)
            versionList(id, app: app)
            downloadBar(id, app: app)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .task(id: "\(id):\(catalog.country):\(store.selected?.uuidString ?? ""):\(appLookupRetry)") {
                await catalog.lookUpAppName(id)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if let pending = purchasePageTarget, pending.appID == id {
                    purchasePageTarget = nil
                    catalog.recordPurchaseStatus(nil, for: id, accountID: pending.accountID)
                }
            }
    }
    func syncAccountRegion() {
        guard let account = store.selectedProfile, account.appleID != nil,
              account.loginCleared != true, store.canUseSelected else {
            catalog.updateAccountCountry(nil)
            return
        }
        catalog.updateAccountCountry(account.storeFront)
    }
    func resumeCatalog() {
        if showAppDetails, Core.appID(appLink) != nil {
            if !catalog.busy && catalog.error == nil && !catalog.versionsLoaded { loadVersions() }
        } else if !editingQuery && !catalog.busy && catalog.error == nil && !query.submitted.isEmpty && !catalog.searched {
            catalog.search(query.submitted)
        }
    }
    func returnToSearch() {
        showAppDetails = false; showVersionEntry = false; searchFocus = nil
        catalog.selectApp(nil)
        resumeCatalog()
        DispatchQueue.main.async {
            guard page == .download, !showAppDetails else { return }
            if let id = resultFocusID, !editingQuery, catalog.apps.contains(where: { $0.id == id }) {
                searchFocus = .results
            } else { searchFocus = .query }
        }
    }
    func searchApps() {
        let term = query.term
        guard !term.isEmpty else { return }
        resultFocusID = nil; resultScrollID = nil; query.submitted = term
        showAppDetails = false; catalog.selectApp(nil); catalog.search(term)
    }
    func loadVersions() {
        guard let id = Core.appID(appLink) else { return }
        catalog.selectApp(id); catalog.loadPublicHistory()
    }
    func loadVersionMetadata() {
        let version = catalog.selectedVersion
        catalog.metadataError = nil
        guard !runner.busy, let id = Core.appID(appLink), !version.isEmpty, catalog.validVersion,
              canDownload, catalog.details[version] == nil else { return }
        let account = store.selected
        run("ipatool", ["get-version-metadata", "--app-id", id, "--external-version-id", version, "--platform", "iphone"], "正在读取所选版本信息") { ok in
            guard store.selected == account, showAppDetails, Core.appID(appLink) == id, catalog.selectedVersion == version else { return }
            guard ok else {
                guard !runner.cancelled else { return }
                if runner.title == "账户身份校验未通过" {
                    catalog.metadataError = alertText
                    return
                }
                let lower = runner.output.lowercased()
                let authOrKeychainFailure = (account.map(accountsNeedingLogin.contains) == true) ||
                    lower.contains("read macos keychain item") || lower.contains("encrypted account session") ||
                    lower.contains("account session key is") || lower.contains("keychain passphrase")
                catalog.metadataError = authOrKeychainFailure ? Core.errorHint(runner.output) : "版本信息暂不可用，仍可按版本 ID 尝试下载。"
                return
            }
            do {
                let detail = try DownloadCatalog.response(CatalogVersion.self, in: runner.output)
                guard DownloadCatalog.canonicalID(detail.externalVersionID) == version else { throw DeskError("返回的版本 ID 不匹配。") }
                catalog.details[version] = detail
            } catch { catalog.metadataError = error.localizedDescription }
        }
    }
}
