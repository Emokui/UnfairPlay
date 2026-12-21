import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Darwin

typealias ViewState<Value> = SwiftUI.State<Value>

private extension Notification.Name {
    static let checkDeskUpdates = Notification.Name("UnfairPlayDesk.checkForUpdates")
}

enum Page: String, CaseIterable, Identifiable {
    case account = "账户与模型", download = "搜索与下载", decrypt = "解密与验证", device = "设备与永签"
    var id: String { rawValue }
    var icon: String { switch self { case .account: "person.crop.circle"; case .download: "arrow.down.circle"; case .decrypt: "lock.open"; case .device: "iphone" } }
}

private struct ModelSetupSelection {
    var appPath = ""
    var ipaPath = ""
    var stamp: Core.FileStamp?
}

struct OperationNotice: Identifiable {
    let id = UUID()
    let title: String
    let detail: String?
    let symbol: String
    let file: URL?
}

struct ActiveDownload {
    let id: String
    let name: String
    let version: String
    let versionID: String
    let directory: URL
    let noUpdate: Bool
}

struct ContentView: View {
    @StateObject var store = Store()
    @StateObject var runner = Runner()
    @StateObject private var componentRunner = Runner()
    @AppStorage("preloadAppleComponents") private var preloadComponents = true
    @ViewState private var showComponentDetails = false
    @ViewState private var components = ComponentStatus()
    @StateObject var catalog = DownloadCatalog()
    @StateObject var updates = UpdateChecker()
    @ObservedObject var theme = DeskTheme.shared
    @StateObject var deviceScanner = DeviceScanner()
    @ViewState var deviceSelection: DeviceIPASelection?
    @ViewState var draggingDeviceIPA = false
    @AppStorage("autoSyncBeforeDeviceInstall") var autoSyncBeforeDeviceInstall = false
    @AppStorage("airfairPrivacyAccepted") var airfairPrivacyAccepted = false
    @AppStorage("keepConvertedC1F2IPA") var keepConvertedC1F2IPA = true
    @AppStorage("deskAppearance") var appearance = "system"
    @ViewState var showUpdateDetails = false
    @ViewState var page: Page = .account
    @ViewState var profileName = ""
    @ViewState var newAppleID = ""
    @ViewState var showAddID = false
    @ViewState var renamingProfile: Profile?
    @ViewState var renameDraft = ""
    @FocusState private var renameFocused: Bool
    @ViewState var showAccountMenu = false
    @ViewState var pendingLogin: Profile?
    @ViewState var lanItem: LANItem?
    @ViewState var trashRequest: TrashRequest?
    @ViewState var confirmationPrompt: DeskConfirmationPrompt?
    @ViewState var downloadHistoryFilter = ""
    @ViewState var showDownloads = false
    @StateObject var references = IPAReferenceMonitor()
    @ViewState var downloadedIPAs = DownloadedIPA.load()
    @AppStorage("fallbackIPADownloadDirectory") var downloadDirectoryPath = ""
    @ViewState var ipaFolderRevision = 0
    @ViewState var appLink = ""
    @ViewState var activeDownload: ActiveDownload?
    @ViewState var versionFilter = ""
    @ViewState var versionDraft = ""
    @ViewState var resultFocusID: Int64?
    @ViewState var resultScrollID: Int64?
    @AppStorage("compactVersions") var compactVersions = true
    @AppStorage("saveProcessedIPAsDirectly") var saveProcessedIPAsDirectly = false
    @FocusState var searchFocus: SearchFocus?
    enum SearchFocus: Hashable { case query, results, versions, filter, draft }
    @ViewState private var draggingFiles = false
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Namespace private var navigation
    var smooth: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.18) }
    @ViewState var query = SearchQuery()
    @ViewState var showAppDetails = false
    @ViewState var purchasePageTarget: (accountID: UUID?, appID: String)?
    @ViewState var showModelSetup = false
    @ViewState var showVersionEntry = false
    @ViewState var preventAppStoreUpdates = false
    @ViewState private var setupSelections: [UUID: ModelSetupSelection] = [:]
    @ViewState var selectedIPAs = IPASelection()
    @ViewState var imports = IPAImportQueue()
    var inputIPAs: [URL] { selectedIPAs.files }
    @ViewState var manuallyAddedIPAs: [URL] = (UserDefaults.standard.stringArray(forKey: "importedIPAPaths") ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL }
    @AppStorage("saveIPAsDirectly") var saveIPAsDirectly = false
    @ViewState var selectedReport: IPASavedReport?
    @ViewState var showOperationDetails = false
    @ViewState var ipaStatuses: [URL: IPAStatusEntry] = [:]
    @ViewState var recentIPAOutputs: [URL] = []
    @ViewState var ipaBatchPosition: String?
    @ViewState var operationAccount = ""
    @ViewState var alertText: String?
    @ViewState var noticeText: String?
    @ViewState var completionNotice: OperationNotice?
    @FocusState private var addIDFocused: Bool
    @ViewState var accountToClear: Profile?
    @ViewState var clearLoginAccount: Profile?
    @ViewState var accountToLogin: Profile?
    @ViewState var appStoreAcquisitionURL: URL?
    @ViewState var accountsNeedingLogin = Set((UserDefaults.standard.stringArray(forKey: "accountsRequiringLogin") ?? []).compactMap(UUID.init(uuidString:)))
    @ViewState var sessionStates: [UUID: Core.SessionAvailability] = [:]
    @ViewState var verifiedAccounts: [UUID: Core.FileStamp] = [:]
    @ViewState var sessionRefresh = UUID()
    var appPath: String {
        get { store.selected.flatMap { setupSelections[$0]?.appPath } ?? "" }
        nonmutating set {
            if let account = store.selected { setupSelections[account, default: ModelSetupSelection()].appPath = newValue }
        }
    }
    var setupIPA: String { store.selected.flatMap { setupSelections[$0]?.ipaPath } ?? "" }
    func selectSetupIPA(_ url: URL, expected: Core.FileStamp? = nil) {
        guard let id = store.selected else { return }
        let file = url.standardizedFileURL
        guard let stamp = expected ?? IPAFileFact.read(file).stamp else {
            noticeText = "所选文件不可用，请重新选择。"
            return
        }
        setupSelections[id, default: ModelSetupSelection()].ipaPath = file.path
        setupSelections[id]?.stamp = stamp
        refreshIPAReferences()
    }
    func selectionChangedNotice() {
        noticeText = "文件已变化或暂不可用，请核对后重新选择。"
    }
    var decryptableIPAs: [URL] { inputIPAs.filter { ipaStatuses[$0]?.status != .clear } }
    var toolDir: URL { Bundle.main.resourceURL!.appendingPathComponent("Tools") }
    func tool(_ name: String) -> URL { toolDir.appendingPathComponent(name) }
    init(store: @autoclosure @escaping () -> Store = Store(), runner: @autoclosure @escaping () -> Runner = Runner(), initialPage: Page = .account) {
        _store = StateObject(wrappedValue: store())
        _runner = StateObject(wrappedValue: runner())
        _page = ViewState(wrappedValue: initialPage)
    }

    private var workspace: some View {
        HStack(spacing: 0) {
            sidebar.zIndex(1)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(page.rawValue).font(.system(size: 23, weight: .semibold))
                        Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if runner.busy {
                        operationIndicator
                            .help("查看阶段耗时与操作详情")
                            .popover(isPresented: $showOperationDetails) {
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    VStack(alignment: .leading, spacing: 12) {
                                        Text("操作详情").font(.system(size: 13, weight: .semibold))
                                        ScrollView {
                                            Text(runner.diagnosticReport(detail: runner.hint ?? ""))
                                                .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }.padding(18).frame(width: 520, height: 360)
                                }
                            }
                    }
                    else if let completionNotice {
                        operationCompletion(completionNotice).id(completionNotice.id)
                            .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.97)))
                    }
                }.frame(maxWidth: DeskAppearance.contentWidth).frame(maxWidth: .infinity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: completionNotice?.id)
                    .padding(.horizontal, 28).padding(.top, 20).padding(.bottom, 18)
                Group {
                    switch page {
                    case .download:
                        downloadView
                    case .decrypt:
                        decryptView
                    case .device:
                        deviceView
                    case .account:
                        ScrollView {
                            accountView.frame(maxWidth: DeskAppearance.contentWidth, alignment: .leading).frame(maxWidth: .infinity)
                                .padding(.bottom, 24)
                        }.scrollIndicators(.hidden)
                    }
                }.id(page).transition(reduceMotion ? .identity : .opacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: page)
                    .padding(.horizontal, 28).frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(DeskAppearance.background)
        }.frame(minWidth: 900, minHeight: 650).font(.system(size: 12)).tint(DeskAppearance.accent)
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    private var activeWorkspace: some View {
        workspace
        .task { await updates.check() }
        .onChange(of: accountsNeedingLogin) {
            UserDefaults.standard.set(accountsNeedingLogin.map(\.uuidString), forKey: "accountsRequiringLogin")
        }
        .onChange(of: store.profiles) { refreshSessions() }
        .onReceive(NotificationCenter.default.publisher(for: .checkDeskUpdates)) { _ in
            checkForUpdates()
        }
        .task {
            guard preloadComponents, components.text == "尚未预下载" else { return }
            startComponentDownload()
        }
        .onAppear {
            if UserDefaults.standard.object(forKey: "saveProcessedIPAsDirectly") == nil {
                UserDefaults.standard.set(saveIPAsDirectly, forKey: "saveProcessedIPAsDirectly")
            }
            catalog.changeAccount(store.selected)
            DeskAppearance.apply(appearance)
            refreshSessions()
            refreshIPAReferences()
        }
        .onChange(of: appearance) { DeskAppearance.apply(appearance) }
        .onChange(of: page) {
            if page != .decrypt { imports = IPAImportQueue() }
            showAccountMenu = false; showDownloads = false; showComponentDetails = false
            showUpdateDetails = false; showOperationDetails = false
            refreshIPAReferences()
        }
    }

    private var fileWorkspace: some View {
        activeWorkspace
        .onChange(of: downloadedIPAs.map(\.id)) { refreshIPAReferences() }
        .onChange(of: selectedIPAs) { refreshIPAReferences() }
        .onChange(of: manuallyAddedIPAs) { UserDefaults.standard.set(manuallyAddedIPAs.map(\.path), forKey: "importedIPAPaths") }
        .onChange(of: alertText) { if alertText != nil { selectedReport = nil; trashRequest = nil; confirmationPrompt = nil; renamingProfile = nil } }
        .onChange(of: store.error) { if store.error != nil { selectedReport = nil; trashRequest = nil; confirmationPrompt = nil; renamingProfile = nil } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            guard store.storageReady else { return }
            let root = store.root
            Task.detached(priority: .utility) {
                // Pending jobs remain registered if another volume is still offline.
                try? WorkStage.recover(root: root)
            }
        }
        .sheet(item: $lanItem) { LANShareSheet(item: $0) }
        .sheet(item: $selectedReport) { IPAReportView(report: $0) }
        .sheet(item: $trashRequest) { req in
            TrashConfirmationSheet(
                request: req,
                confirm: { performConfirmedTrash(req) },
                cancel: { trashRequest = nil }
            )
        }
        .sheet(item: $confirmationPrompt) { prompt in
            DeskConfirmationSheet(prompt: prompt, dismiss: { confirmationPrompt = nil })
        }
        .sheet(item: $renamingProfile) { account in
            VStack(spacing: 13) {
                DeskSheetHeader(
                    symbol: "pencil",
                    title: "更改显示名称",
                    message: "仅修改此账户在本地界面中的展示名称，不影响登录会话与模型。",
                    subtitle: account.appleID ?? account.requestedAppleID ?? ""
                )
                TextField("显示名称", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($renameFocused)
                    .onSubmit { submitProfileRename(account) }
                    .padding(.vertical, 4)
                HStack(spacing: 10) {
                    if let identity = account.appleID ?? account.requestedAppleID,
                       !identity.isEmpty,
                       renameDraft.trimmingCharacters(in: .whitespacesAndNewlines) != identity {
                        Button("使用 Apple ID") { renameDraft = identity }
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                    }
                    Spacer()
                    Button("取消", role: .cancel) { renamingProfile = nil; renameDraft = "" }
                        .keyboardShortcut(.cancelAction)
                    Button("保存") { submitProfileRename(account) }
                        .buttonStyle(DeskPrimaryButtonStyle(compact: true))
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
            .frame(width: 380)
            .onAppear { renameFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshIPAReferences()
            if !runner.busy { refreshSessions() }
            if page == .decrypt || page == .device { ipaFolderRevision += 1 }
            if page == .device && !runner.busy { deviceScanner.refresh() }
        }
    }

    private var taskWorkspace: some View {
        fileWorkspace
        .onChange(of: runner.busy) {
            if !runner.busy { showOperationDetails = false; refreshSessions() }
            if runner.busy { showAccountMenu = false }
            else {
                if store.selectedProfile?.storeFront == nil { syncAccountRegion() }
            }
        }
        .onChange(of: runner.componentsReady) {
            if runner.componentsReady { components.finish(success: true) }
        }
        .onChange(of: runner.canReply) {
            if runner.canReply { showDownloads = false; selectedReport = nil; trashRequest = nil; confirmationPrompt = nil; renamingProfile = nil; showOperationDetails = false }
        }
        .onChange(of: store.selected) {
            completionNotice = nil
            showAccountMenu = false
            showModelSetup = false
            showVersionEntry = false; versionDraft = ""; versionFilter = ""
            purchasePageTarget = nil
            refreshIPAReferences()
            catalog.changeAccount(store.selected)
            let previousCountry = catalog.country
            syncAccountRegion()
            if page == .download && previousCountry == catalog.country { resumeCatalog() }
        }
        .onChange(of: catalog.country) { if page == .download { resumeCatalog() } }
        .onChange(of: store.selectedProfile?.storeFront) { syncAccountRegion() }
        .onChange(of: store.selectedProfile?.storeFrontCountry) { syncAccountRegion() }
        .onChange(of: canDownload) { syncAccountRegion() }
    }

    private var workspaceWithSheets: some View {
        taskWorkspace
        .sheet(isPresented: $showAddID, onDismiss: {
            if let account = pendingLogin {
                pendingLogin = nil
                login(account)
            }
        }) {
            VStack(spacing: 12) {
                DeskSheetHeader(symbol: "person.crop.circle.badge.plus", title: "添加新 ID",
                                message: "为这个 Apple ID 创建独立的账户档案。")
                VStack(spacing: 8) {
                    TextField("Apple ID（邮箱或手机号）", text: $newAppleID).focused($addIDFocused)
                    TextField("显示名称（可选）", text: $profileName)
                }.textFieldStyle(.roundedBorder).controlSize(.large).padding(.vertical, 5)
                HStack(spacing: 10) {
                    Spacer()
                    Button("取消", role: .cancel) { showAddID = false; newAppleID = ""; profileName = "" }
                        .keyboardShortcut(.cancelAction)
                    Button("添加并登录", action: addAppleID).buttonStyle(DeskPrimaryButtonStyle(compact: true))
                        .disabled(newAppleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 380).onAppear { addIDFocused = true }
        }
        .sheet(isPresented: Binding(get: { runner.canReply && !showAddID && selectedReport == nil && trashRequest == nil && confirmationPrompt == nil && renamingProfile == nil }, set: { presented in
            if !presented && runner.canReply && Date().timeIntervalSince(runner.lastReplyAt) > 0.35 && !showAddID && selectedReport == nil && trashRequest == nil && confirmationPrompt == nil && renamingProfile == nil { runner.stop() }
        })) {
            if let prompt = runner.inputPrompt {
                CredentialSheet(prompt: prompt, account: operationAccount, submit: runner.reply, cancel: runner.stop)
                    .id("\(prompt)-\(runner.promptSequence)").interactiveDismissDisabled()
            }
        }
        .sheet(isPresented: Binding(
            get: { (alertText != nil || store.error != nil) && !showAddID && selectedReport == nil && lanItem == nil && trashRequest == nil && confirmationPrompt == nil && renamingProfile == nil && !runner.canReply },
            set: { if !$0 && !showAddID && selectedReport == nil && lanItem == nil && trashRequest == nil && confirmationPrompt == nil && renamingProfile == nil && !runner.canReply { dismissDiagnosticAlert() } }
        )) {
            if let detail = alertText ?? store.error {
                DiagnosticAlertSheet(
                    detail: detail,
                    safeDetail: runner.safeDetail(detail),
                    appStoreURL: appStoreAcquisitionURL,
                    reloginAccount: accountToLogin,
                    exportDiagnostic: { exportDiagnostic(detail) },
                    openAppStore: { url in
                        dismissDiagnosticAlert()
                        NSWorkspace.shared.open(url)
                    },
                    relogin: { account in
                        dismissDiagnosticAlert()
                        store.selected = account.id
                        run("ipatool", ["auth", "login"], "正在重新登录“\(account.name)”", accountID: account.id)
                    },
                    dismiss: dismissDiagnosticAlert
                )
            }
        }
        .alert("提示", isPresented: Binding(
            get: { noticeText != nil && lanItem == nil && trashRequest == nil && confirmationPrompt == nil && renamingProfile == nil },
            set: { if !$0 && lanItem == nil && trashRequest == nil && confirmationPrompt == nil && renamingProfile == nil { noticeText = nil; clearLoginAccount = nil } }
        ), presenting: noticeText) { _ in
            if let account = clearLoginAccount {
                Button("重新登录") {
                    clearLoginAccount = nil
                    noticeText = nil
                    store.selected = account.id
                    login(account)
                }
                Button("稍后", role: .cancel) {
                    clearLoginAccount = nil
                    noticeText = nil
                }
            } else {
                Button("好") { noticeText = nil }
            }
        } message: { detail in Text(detail) }
    }

    var body: some View {
        workspaceWithSheets
    }
    private func startComponentDownload() {
        guard !componentRunner.busy else { return }
        componentRunner.background = true
        componentRunner.launch(tool("ipatool"), ["--format", "json", "--non-interactive", "prepare-components"],
                               title: "正在检查组件缓存") { ok in
            components.finish(success: ok, cancelled: componentRunner.cancelled, hint: componentRunner.hint)
        }
    }

    private var componentControl: some View {
        let foreground = runner.preparingComponents
        let source = foreground ? runner : componentRunner
        let busy = source.busy
        let ready = components.ready
        let status = components.text
        let failed = components.failed
        let icon = ready ? "checkmark.icloud" : (failed ? "exclamationmark.icloud" : "icloud.and.arrow.down")
        return Button { showComponentDetails.toggle() } label: {
            HStack(spacing: 4) {
                if busy {
                    ZStack {
                        Circle().stroke(DeskAppearance.accent.opacity(0.18), lineWidth: 2)
                        if let fraction = source.progress {
                            Circle().trim(from: 0, to: fraction)
                                .stroke(DeskAppearance.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        } else { ProgressView().controlSize(.mini) }
                    }.frame(width: 13, height: 13).animation(smooth, value: source.progress)
                    if let percent = source.percentage {
                        Text(percent).font(.system(size: 10, weight: .medium)).monospacedDigit()
                    }
                } else {
                    Image(systemName: icon).font(.system(size: 13))
                }
            }
            .foregroundStyle(busy ? DeskAppearance.accent : (failed ? Color.orange : Color.secondary))
            .frame(minWidth: 22, minHeight: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(busy ? source.title : "认证组件 · \(status)")
        .accessibilityLabel("认证组件")
        .accessibilityValue(busy ? (source.percentage ?? source.title) : status)
        .popover(isPresented: $showComponentDetails, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("认证组件").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if busy {
                        Text(source.percentage ?? "检查中").monospacedDigit()
                            .foregroundStyle(DeskAppearance.accent)
                    } else {
                        Text(ready ? "已就绪" : status).foregroundStyle(.secondary)
                    }
                }
                if busy {
                    ProgressView(value: source.progress).progressViewStyle(.linear).controlSize(.small)
                    Text(source.title).monospacedDigit().foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(source.componentSteps.map { "准备进度 · 已完成 \($0) 步" } ?? "正在检查已保存的组件")
                        .font(.caption).foregroundStyle(.secondary)
                } else if failed, let hint = components.detail {
                    Text(hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !busy, let date = components.lastSuccess {
                    Text("上次准备成功 · " + date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Toggle("启动时自动准备", isOn: $preloadComponents)
                    .toggleStyle(.switch).controlSize(.small)
                if componentRunner.busy {
                    Button("停止预下载") { componentRunner.stop() }.buttonStyle(.link)
                } else if !busy {
                    Button(ready ? "重新检查并准备" : (failed ? "重新准备" : "立即准备")) { startComponentDownload() }.buttonStyle(.link)
                }
            }.font(.system(size: 12)).padding(18).frame(width: 272, alignment: .leading)
        }
        .onChange(of: preloadComponents) {
            if preloadComponents { startComponentDownload() }
            else if componentRunner.busy { componentRunner.stop() }
        }
    }

    private func checkForUpdates() {
        showAccountMenu = false
        showComponentDetails = false
        showOperationDetails = false
        showDownloads = false
        Task { @MainActor in
            showUpdateDetails = true
            await updates.check(manual: true)
        }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 9) {
                if let icon = DeskAppearance.icon {
                    Image(nsImage: icon).resizable().scaledToFit().frame(width: 34, height: 34)
                        .accessibilityHidden(true)
                }
                Text("UnfairPlay").font(.system(size: 17, weight: .bold, design: .rounded))
            }.padding(.leading, 7).padding(.top, 22)
            VStack(spacing: 8) {
                ForEach(Page.allCases) { item in
                    Button { withAnimation(smooth) { page = item } } label: {
                        HStack(spacing: 12) {
                            Image(systemName: item.icon).font(.system(size: 15, weight: .medium)).frame(width: 20)
                            Text(item.rawValue).font(.system(size: 13, weight: page == item ? .semibold : .regular)).lineLimit(1)
                            Spacer(minLength: 0)
                        }.padding(.horizontal, 13).padding(.vertical, 13)
                            .foregroundStyle(page == item ? Color.white : Color.primary.opacity(0.65))
                            .background {
                                if page == item {
                                    RoundedRectangle(cornerRadius: 10).fill(DeskAppearance.activeFill)
                                        .matchedGeometryEffect(id: "activePage", in: navigation)
                                }
                            }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).deskHover()
                        .accessibilityAddTraits(page == item ? .isSelected : [])
                }
            }.animation(smooth, value: page)
            Spacer()
            accountSwitcher
            HStack {
                Menu {
                    Picker("外观", selection: $appearance) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }.pickerStyle(.inline)
                } label: {
                    Image(systemName: "circle.lefthalf.filled").font(.system(size: 13)).frame(width: 22, height: 22)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("外观").accessibilityLabel("外观")
                componentControl
                Spacer(minLength: 4)
                Button(action: checkForUpdates) {
                    HStack(spacing: 4) {
                        if updates.available != nil { Image(systemName: "arrow.up.circle.fill") }
                        Text(updates.available.map { "更新 \($0)" } ?? UpdateChecker.currentVersion).lineLimit(1)
                    }
                }.buttonStyle(.plain)
                    .foregroundStyle(updates.available == nil ? Color.secondary : DeskAppearance.accent)
                    .help(updates.available.map { "发现新版本 \($0)，点击查看" } ?? "检查更新")
                    .popover(isPresented: $showUpdateDetails, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("软件更新").font(.system(size: 13, weight: .semibold))
                            if updates.checking {
                                ProgressView("正在检查更新…").controlSize(.small)
                            } else if let version = updates.available {
                                if let error = updates.message {
                                    Text(error).foregroundStyle(.orange)
                                    Text("上次检查发现 \(version)").font(.system(size: 12))
                                } else {
                                    Text("新版本 \(version) 已发布。").font(.system(size: 12))
                                }
                                Button("查看更新") { NSWorkspace.shared.open(UpdateChecker.releaseURL); showUpdateDetails = false }
                                    .buttonStyle(DeskPrimaryButtonStyle(compact: true))
                            } else {
                                Text(updates.statusText).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        }.padding(18).frame(width: 230, alignment: .leading)
                    }
            }.font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 6)
        }.padding(14).frame(width: 192).frame(maxHeight: .infinity).background(DeskAppearance.sidebar)
    }
    private func profileStoreCode(_ profile: Profile) -> String? {
        StorefrontRegions.country(forStoreFront: profile.storeFront)
    }

    private func profileSessionUsable(_ profile: Profile) -> Bool {
        profile.appleID != nil && profile.loginCleared != true && profile.deletionPending != true
            && !requiresLogin(profile.id) && sessionStates[profile.id]?.usable == true
    }

    private func profileSessionWarning(_ profile: Profile) -> Bool {
        profile.deletionPending == true || requiresLogin(profile.id)
    }

    @ViewBuilder
    private func profileAvatarBadge(_ profile: Profile?, size: CGFloat = 28) -> some View {
        if let profile, let code = profileStoreCode(profile) {
            Text(code)
                .font(.system(size: size * 0.38, weight: .bold, design: .rounded))
                .foregroundStyle(DeskAppearance.accent)
                .frame(width: size, height: size)
                .background(DeskAppearance.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: size * 0.3))
        } else {
            Image(systemName: "person.crop.circle.fill")
                .resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(DeskAppearance.accent.opacity(0.8))
        }
    }

    var accountSwitcher: some View {
        HStack(spacing: 6) {
            Button { showAccountMenu.toggle() } label: {
                HStack(spacing: 8) {
                    profileAvatarBadge(store.selectedProfile, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(store.selectedProfile?.name ?? "暂无账户")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(.primary)
                            if let id = store.selected, store.modelCheckStates[id] == .valid {
                                Image(systemName: "cube.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(DeskAppearance.accent.opacity(0.85))
                                    .help("此账户模型已就绪")
                            }
                        }
                        if let profile = store.selectedProfile {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(profileSessionWarning(profile) ? Color.orange : (profileSessionUsable(profile) ? Color.green : Color.secondary.opacity(0.45)))
                                    .frame(width: 5.5, height: 5.5)
                                Text(shortAccountStatus(profile)).font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                            .help(profileSummary(profile))
                        } else {
                            Text("点击右侧添加 ID").font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                    }.lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.profiles.isEmpty)
            .help("查看与切换账户会话")
            .accessibilityLabel("切换账户")
            .accessibilityValue(store.selectedProfile.map { $0.name + " · " + profileSummary($0) } ?? "暂无账户")
            .popover(isPresented: $showAccountMenu, arrowEdge: .trailing) {
                accountMenuContents.onExitCommand { showAccountMenu = false }
            }

            Button { showAccountMenu = false; newAppleID = ""; profileName = ""; showAddID = true } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 28)
                    .background(DeskAppearance.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .foregroundStyle(DeskAppearance.accent)
            .help("添加新 Apple ID")
            .accessibilityLabel("添加账户")
        }
        .padding(8)
        .background(DeskAppearance.surface.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.04), lineWidth: 1))
        .disabled(runner.busy || !store.storageReady)
    }

    private func profileSummary(_ profile: Profile) -> String {
        let region = StorefrontRegions.country(forStoreFront: profile.storeFront).map { StorefrontRegions.name(for: $0) }
        return [region, accountStatus(profile)].compactMap { $0 }.joined(separator: " · ")
    }

    private func compactProfileTitle(_ profile: Profile) -> String {
        if let at = profile.name.firstIndex(of: "@"), at > profile.name.startIndex {
            return String(profile.name[..<at])
        }
        return profile.name
    }

    @ViewBuilder
    private func accountMenuRow(_ profile: Profile) -> some View {
        let isSelected = store.selected == profile.id
        let modelValid = store.modelCheckStates[profile.id] == .valid
        let regionName = profileStoreCode(profile).map { StorefrontRegions.name(for: $0) }

        Button {
            showAccountMenu = false
            store.selected = profile.id
        } label: {
            HStack(spacing: 8) {
                profileAvatarBadge(profile, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(compactProfileTitle(profile))
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1).truncationMode(.tail)
                        if modelValid {
                            Text("模型")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(DeskAppearance.accent)
                                .padding(.horizontal, 4.5).padding(.vertical, 1)
                                .background(DeskAppearance.accent.opacity(0.11), in: Capsule())
                                .fixedSize()
                        }
                    }
                    HStack(spacing: 4) {
                        Circle()
                            .fill(profileSessionWarning(profile) ? Color.orange : (profileSessionUsable(profile) ? Color.green : Color.secondary.opacity(0.45)))
                            .frame(width: 5, height: 5)
                        Text([regionName, shortAccountStatus(profile)].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DeskAppearance.accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? DeskAppearance.accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .deskHover()
        .help(profileSummary(profile))
    }

    var accountMenuContents: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("账户与会话").font(.system(size: 12, weight: .semibold))
                Text("\(store.profiles.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button {
                    refreshSessions(showNotice: true)
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11)).frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("重新核对本地会话文件")
            }
            .padding(.horizontal, 4)

            if store.profiles.count <= 4 {
                VStack(spacing: 2) {
                    ForEach(store.profiles) { profile in accountMenuRow(profile) }
                }
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(store.profiles) { profile in accountMenuRow(profile) }
                    }
                }.frame(maxHeight: 216)
            }

            Divider()

            HStack(spacing: 6) {
                if let account = store.selectedProfile, !canDownload && !sessionCheckPending && store.canUseSelected {
                    Button(needsSelectedLogin ? "重登" : "登录") {
                        showAccountMenu = false
                        login(account)
                    }
                    .controlSize(.small)
                }
                Button {
                    showAccountMenu = false
                    newAppleID = ""; profileName = ""; showAddID = true
                } label: {
                    Label("添加…", systemImage: "plus")
                }
                .controlSize(.small)
                Spacer(minLength: 4)
                if page != .account {
                    Button("管理") {
                        showAccountMenu = false
                        withAnimation(smooth) { page = .account }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }
            }
        }
        .padding(11)
        .frame(width: 212)
        .disabled(runner.busy || !store.storageReady)
    }
    var subtitle: String {
        switch page {
        case .account: "管理 Apple ID 与对应模型。"
        case .download: "查找应用，选择版本，保存到本机。"
        case .decrypt: "使用当前账户的模型处理 IPA。"
        case .device: "同步 3u AirFair 设备授权，将加密 IPA 转换为 c1f2 永久签名并直装到 iOS 设备。"
        }
    }
    private var multiAccountOverviewBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.profiles) { profile in
                    let active = store.selected == profile.id
                    let modelReady = store.modelCheckStates[profile.id] == .valid
                    Button {
                        withAnimation(smooth) { store.selected = profile.id }
                    } label: {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(profileSessionWarning(profile) ? Color.orange : (profileSessionUsable(profile) ? Color.green : Color.secondary.opacity(0.45)))
                                .frame(width: 6, height: 6)
                            Text(profile.name)
                                .font(.system(size: 12, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                            if let code = profileStoreCode(profile) {
                                Text(code)
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundStyle(active ? DeskAppearance.accent : .secondary)
                            }
                            if modelReady {
                                Image(systemName: "cube.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(DeskAppearance.accent)
                                    .help("模型已就绪")
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(active ? DeskAppearance.accent.opacity(0.13) : DeskAppearance.surface,
                                    in: Capsule())
                        .overlay(Capsule().strokeBorder(active ? DeskAppearance.accent.opacity(0.4) : Color.primary.opacity(0.05), lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(profileSummary(profile))
                }
                Button {
                    newAppleID = ""; profileName = ""; showAddID = true
                } label: {
                    Label("添加 ID", systemImage: "plus")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DeskAppearance.accent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(DeskAppearance.accent.opacity(0.07), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(runner.busy)
            }
        }
        .disabled(runner.busy || !store.storageReady)
    }

    private func promptTermsAcceptance(_ account: Profile) {
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "doc.text.magnifyingglass",
            title: "需要先确认最新 App Store 条款",
            subtitle: account.appleID ?? account.name,
            message: "Apple 要求此账户先阅读并同意更新后的 App Store 条款与条件，UnfairPlay 不会静默代您签署协议。",
            highlights: [
                "请使用同一 Apple ID 在系统 App Store 或 iOS 设备上阅读并同意最新条款",
                "确认完成后直接返回重试获取或下载即可，无需清除本地登录会话"
            ],
            confirmTitle: "打开 App Store",
            destructive: false,
            action: {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/App Store.app"))
            }
        )
    }

    private func promptClearLogin(_ account: Profile) {
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "key.slash",
            title: "清除“\(account.name)”的登录信息？",
            subtitle: account.appleID ?? account.requestedAppleID,
            message: "将移除此账户档案保存的登录凭据与本地 Cookie，再次下载前需要重新登录。",
            highlights: ["此账户已导入或初始化的模型文件保留", "其他账户档案及已下载的 IPA 不受影响"],
            confirmTitle: "清除登录信息",
            destructive: true,
            action: { clearLogin(account) }
        )
    }

    private func promptDeleteModel(_ account: Profile) {
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "trash",
            title: "删除“\(account.name)”的当前模型？",
            subtitle: store.modelSelectors[account.id].flatMap { $0.isEmpty ? nil : "Selector · " + $0.sorted().joined(separator: ", ") },
            message: "该账户档案内的所有已保存模型文件将移入系统废纸篓。",
            highlights: ["账户档案、登录会话与其他账户的模型保留", "删除后需重新导入或初始化模型才能解密或转换 c1f2"],
            confirmTitle: "移入废纸篓",
            destructive: true,
            action: { deleteModel(account) }
        )
    }

    private func promptDeleteAccount(_ account: Profile) {
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "person.crop.circle.badge.minus",
            title: "删除“\(account.name)”账户档案？",
            subtitle: account.appleID ?? account.requestedAppleID,
            message: "此操作将彻底移除该账户的所有本地资料，不移入废纸篓且无法撤销。",
            highlights: ["彻底清除登录凭据、加密会话目录、模型目录与关联报告", "其他账户档案及磁盘上已导出的 IPA 文件保留"],
            confirmTitle: "彻底删除档案",
            destructive: true,
            action: { deleteAccount(account) }
        )
    }

    var accountView: some View {
        VStack(alignment: .leading, spacing: 16) {
            if store.profiles.isEmpty {
                DeskEmptyState(symbol: "person.crop.circle.badge.plus", title: "从一个 Apple ID 开始", message: "独立保存登录会话与模型，随时切换账户。")
                    .frame(height: 230)
                Button("添加 Apple ID") { newAppleID = ""; profileName = ""; showAddID = true }
                    .buttonStyle(DeskPrimaryButtonStyle(compact: true)).frame(maxWidth: .infinity).disabled(runner.busy)
            } else {
                if store.profiles.count >= 2 {
                    multiAccountOverviewBar
                }
                HStack(spacing: 14) {
                    profileAvatarBadge(store.selectedProfile, size: 38)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(store.selectedProfile?.name ?? "账户").font(.system(size: 16, weight: .medium)).textSelection(.enabled)
                        if let profile = store.selectedProfile {
                            let identity = profile.appleID ?? profile.requestedAppleID
                            if let identity, identity != profile.name {
                                Text(identity).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            HStack(spacing: 9) {
                                Label(accountStatus(profile), systemImage: canDownload ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(needsSelectedLogin ? Color.orange : (canDownload ? DeskAppearance.accent : Color.secondary))
                                if let region = StorefrontRegions.country(forStoreFront: profile.storeFront) {
                                    Label(StorefrontRegions.name(for: region), systemImage: "globe").foregroundStyle(.secondary)
                                        .help("账户商店地区")
                                }
                            }.font(.caption)
                        }
                    }
                    Spacer()
                    if canDownload {
                        Button {
                            withAnimation(smooth) { page = .download; showAppDetails = false }
                            catalog.selectApp(nil)
                            focusSearch()
                        } label: { Label("搜索应用", systemImage: "magnifyingglass") }
                            .buttonStyle(DeskPrimaryButtonStyle(compact: true))
                    } else if sessionCheckPending {
                        ProgressView("正在核对会话…").controlSize(.small)
                    } else if sessionCheckFailed {
                        Button("重新检查") { refreshSessions(showNotice: true) }.disabled(runner.busy)
                    } else if let account = store.selectedProfile, store.canUseSelected {
                        Button(needsSelectedLogin ? "重新登录" : "继续登录") { login(account) }
                            .buttonStyle(DeskPrimaryButtonStyle(compact: true)).disabled(runner.busy)
                    }
                    Menu {
                        Button("查看状态") { showLocalSessionStatus() }
                            .disabled(!store.canUseSelected)
                        Button("更改显示名称…") {
                            if let account = store.selectedProfile {
                                renameDraft = account.name
                                renamingProfile = account
                            }
                        }
                        .disabled(!store.canUseSelected)
                        if let account = store.selectedProfile, !canDownload && !sessionCheckPending {
                            Button("继续登录") { login(account) }.disabled(!store.canUseSelected)
                        }
                        Divider()
                        Button("清除此账户登录…", role: .destructive) {
                            if let account = store.selectedProfile { promptClearLogin(account) }
                        }
                        .disabled(!store.canUseSelected || store.selectedProfile?.loginCleared == true ||
                                  (store.selectedProfile?.appleID == nil && !needsSelectedLogin))
                        Button("删除此账户档案…", role: .destructive) {
                            if let account = store.selectedProfile { promptDeleteAccount(account) }
                        }
                    } label: { Image(systemName: "ellipsis").frame(width: 20, height: 20) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("账户操作").accessibilityLabel("账户操作").disabled(runner.busy)
                }.padding(20).deskCard()
                if store.selectedProfile?.deletionPending == true {
                    Text("此档案删除未完成，请从账户菜单继续删除。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("账户模型", systemImage: "square.stack.3d.up")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Menu {
                            Button("打开模型目录") { if let url = store.profileURL { NSWorkspace.shared.open(url) } }
                            Button("重新校验模型") { store.refreshModel(force: true) }.disabled(runner.busy)
                            Divider()
                            Button("删除当前模型…", role: .destructive) {
                                if let account = store.selectedProfile { promptDeleteModel(account) }
                            }
                            .disabled(runner.busy || !store.canUseSelected)
                        } label: { Image(systemName: "ellipsis").frame(width: 20, height: 20) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("模型操作")
                    }
                    modelStatus
                    if store.modelReady, let id = store.selected,
                       let selectors = store.modelSelectors[id], !selectors.isEmpty {
                        HStack(spacing: 6) {
                            Text("绑定许可").font(.system(size: 11)).foregroundStyle(.secondary)
                            ForEach(selectors.sorted(), id: \.self) { selector in
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(selector, forType: .string)
                                    showCompletion("已复制 Selector", detail: selector, duration: 2.5)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(selector).font(.system(size: 10.5, design: .monospaced))
                                        Image(systemName: "doc.on.doc").font(.system(size: 8.5))
                                    }
                                    .foregroundStyle(DeskAppearance.accent)
                                    .padding(.horizontal, 8).padding(.vertical, 2.5)
                                    .background(DeskAppearance.accent.opacity(0.09), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("点击复制 FairPlay Selector ID")
                            }
                        }
                    }
                    HStack(spacing: 10) {
                        Button("导入模型…", action: importModel).controlSize(.small).disabled(runner.busy)
                        Spacer()
                        Button {
                            withAnimation(smooth) { showModelSetup.toggle() }
                        } label: {
                            HStack(spacing: 6) {
                                Text(showModelSetup ? "收起初始化" : "初始化模型")
                                Image(systemName: showModelSetup ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .medium))
                            }.font(.system(size: 11))
                        }.buttonStyle(.borderless)
                    }.disabled(!store.canUseSelected)
                    if showModelSetup {
                        Divider()
                        modelSetupView
                    }
                }.padding(20).deskCard()
                HStack(spacing: 14) {
                    Image(systemName: "folder").font(.system(size: 19)).foregroundStyle(DeskAppearance.accent)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("默认下载文件夹").font(.system(size: 13, weight: .medium))
                        Text(defaultDownloadFolder.path).font(.system(size: 12)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(defaultDownloadFolder.path)
                    }
                    Spacer()
                    Button("打开") { if let directory = downloadDirectory() { NSWorkspace.shared.open(directory) } }
                    Button("更改…") { chooseDefaultDownloadFolder() }.disabled(runner.busy)
                }.padding(20).deskCard()
                if store.unresolvedReports > 0 {
                    HStack {
                        Text("\(store.unresolvedReports) 份旧报告待确认归属").foregroundStyle(.secondary)
                        Spacer()
                        Button("查看报告") { NSWorkspace.shared.open(store.root.appendingPathComponent("Reports")) }
                    }.font(.caption)
                }
            }
        }.disabled(!store.storageReady)
    }
    var modelStatus: some View {
        Label(store.modelMessage, systemImage: store.modelReady ? "checkmark.circle.fill" : "circle.dashed")
            .font(.system(size: 12)).foregroundStyle(store.modelReady ? DeskAppearance.accent : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
    var modelSetupView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("先在 Mac App Store 登录对应 ID，安装并打开兼容的 iPhone / iPad 应用，再选择应用与匹配 IPA。")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(3)
            VStack(spacing: 0) {
                pathRow("已安装应用", path: appPath, label: "选择应用", icon: "app") { chooseApp() }
                Divider().padding(.horizontal, 12)
                HStack(spacing: 10) {
                    Image(systemName: "doc.zipper").font(.system(size: 18, weight: .light)).foregroundStyle(DeskAppearance.accent).frame(width: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("匹配 IPA").font(.system(size: 11, weight: .medium))
                        Text(setupIPA.isEmpty ? "尚未选择" : URL(fileURLWithPath: setupIPA).lastPathComponent)
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(setupIPA)
                    }
                    Spacer(minLength: 10)
                    let candidates = verifiedDownloads.sorted { a, b in
                        (a.accountID == store.selected ? 0 : 1) < (b.accountID == store.selected ? 0 : 1)
                    }
                    if !candidates.isEmpty {
                        Menu("从已下载选择") {
                            ForEach(candidates.prefix(15)) { item in
                                Button("\(item.appName) (\(item.url.lastPathComponent))") {
                                    Task { @MainActor in
                                        let verified = await item.verifiedFile()
                                        guard let stamp = verified.stamp else {
                                            noticeText = "\(verified.issue ?? "暂时无法核对文件")，已停止操作。"
                                            refreshIPAReferences()
                                            return
                                        }
                                        selectSetupIPA(item.url, expected: stamp)
                                    }
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                    Button("选择 IPA") { chooseIPA(in: defaultDownloadFolder) { selectSetupIPA($0) } }.controlSize(.small)
                }.padding(12)
            }.background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 10))
            HStack(spacing: 12) {
                Text("需要管理员授权，已有模型会保留。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Button("授权并初始化", action: setup).buttonStyle(DeskPrimaryButtonStyle(compact: true))
                    .disabled(runner.busy || !store.canUseSelected || appPath.isEmpty || setupIPA.isEmpty)
            }
        }
    }
    var ipaLibraryFiles: [URL] {
        let valid = downloadedIPAs.filter { $0.issue(in: references.facts) == nil }.map(\.url)
        return recentIPAOutputs + manuallyAddedIPAs.filter { references.facts[$0] != .missing } + valid
    }
    var decryptView: some View {
        let folder = defaultDownloadFolder.standardizedFileURL
        return VStack(alignment: .leading, spacing: 11) {
            IPAFolderList(
                folder: folder,
                revision: ipaFolderRevision,
                chosen: $selectedIPAs, imports: $imports, changedSelection: selectionChangedNotice,
                additionalFiles: ipaLibraryFiles,
                statuses: Binding(get: { ipaStatuses }, set: { entries in
                    if folder == defaultDownloadFolder.standardizedFileURL { ipaStatuses = entries }
                }),
                profiles: store.profiles,
                selectedAccount: store.selected,
                modelSelectors: store.modelSelectors,
                modelCheckStates: store.modelCheckStates,
                downloads: downloadedIPAs,
                canSwitchAccount: !runner.busy && store.storageReady,
                switchAccount: { store.selected = $0 },
                viewReport: showIPAReport,
                sendToDevice: { file in openInDevicePermasign(file, expected: ipaStatuses[file]?.stamp ?? selectedIPAs.stamps[file]) },
                trashSingle: trashSingleIPA,
                changeFolder: { chooseDefaultDownloadFolder() },
                browse: addIPAsFromPicker
            )
            .overlay {
                if draggingFiles {
                    RoundedRectangle(cornerRadius: 16).fill(DeskAppearance.accent.opacity(0.07))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DeskAppearance.accent, style: StrokeStyle(lineWidth: 2, dash: [7,4])))
                        .allowsHitTesting(false)
                }
            }.animation(smooth, value: draggingFiles)
            if imports.pending {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在核对添加的文件…")
                    Button("取消添加") { imports = IPAImportQueue() }.buttonStyle(.link)
                }
            }
            if !inputIPAs.isEmpty {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Toggle("处理后直接保存到默认文件夹", isOn: $saveProcessedIPAsDirectly)
                            .toggleStyle(.checkbox).font(.system(size: 11))
                            .help(defaultDownloadFolder.path).disabled(runner.busy)
                        Text("·").foregroundStyle(.tertiary)
                        modelStatus.lineLimit(1)
                        Spacer(minLength: 8)
                        Button("永久安装到设备…") {
                            if let file = inputIPAs.first {
                                openInDevicePermasign(file, expected: selectedIPAs.stamps[file])
                            }
                        }.controlSize(.small).disabled(inputIPAs.count != 1 || runner.busy)
                        Button("一键安装…") {
                            if let file = inputIPAs.first, let stamp = selectedIPAs.stamps[file] {
                                lanItem = LANItem(url: file, stamp: stamp)
                            }
                        }.controlSize(.small).disabled(inputIPAs.count != 1 || runner.busy)
                        Button("查看报告") { if let file = inputIPAs.first { showIPAReport(file) } }
                            .controlSize(.small).disabled(inputIPAs.count != 1)
                    }
                    HStack(spacing: 10) {
                        Group {
                            Button { processSelectedIPAs(verifyOnly: false) } label: {
                                Label("解密并保存", systemImage: "lock.open")
                            }.buttonStyle(DeskPrimaryButtonStyle(compact: false)).controlSize(.regular)
                                .disabled(decryptableIPAs.isEmpty)
                                .help("使用当前账户的模型解密")
                            Button("仅验证") { processSelectedIPAs(verifyOnly: true) }
                                .controlSize(.regular).help("验证所选 IPA")
                        }.disabled(runner.busy || inputIPAs.isEmpty || !store.modelReady || !store.canUseSelected)
                        Button {
                            convertSelectedDecryptIPAsToC1F2()
                        } label: {
                            Label("转为 c1f2 永签", systemImage: "checkmark.seal")
                        }
                        .controlSize(.regular)
                        .disabled(runner.busy || c1f2EligibleSelectedIPAs.isEmpty)
                        .help("保留原始加密与 Apple 签名，重个性化为 3u c1f2 永久签名 IPA")
                        if inputIPAs.count > decryptableIPAs.count {
                            let skipped = inputIPAs.count - decryptableIPAs.count
                            Text("\(skipped) 份无需解密").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("移到废纸篓（\(inputIPAs.count)）…", role: .destructive, action: trashSelectedIPAs)
                            .controlSize(.regular)
                            .disabled(runner.busy || inputIPAs.isEmpty)
                            .help("将选中的 IPA 移到废纸篓")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .deskCard(cornerRadius: 12)
            }
        }
        .animation(smooth, value: inputIPAs.isEmpty)
        .padding(.bottom, 16)
        .frame(maxWidth: DeskAppearance.contentWidth, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        .task(id: store.profiles.map(\.id)) { store.refreshAllModels() }
        .onChange(of: ipaFolderRevision) { store.refreshAllModels() }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $draggingFiles) { providers in
            return acceptDroppedFiles(providers)
        }
    }
    // Both trash entry points must invalidate the same references before
    // the next refresh. Leave failed items and unrelated selections alone.
    func completeIPATrash(removed: Set<String>, failures: [String]) {
        if !removed.isEmpty {
            manuallyAddedIPAs.removeAll { removed.contains($0.standardizedFileURL.path) }
            let gone = Set(selectedIPAs.files.filter { removed.contains($0.path) })
            if !gone.isEmpty { selectedIPAs.remove(gone) }
            recentIPAOutputs.removeAll { removed.contains($0.standardizedFileURL.path) }
            for (id, entry) in setupSelections where removed.contains(entry.ipaPath) {
                setupSelections[id]?.ipaPath = ""
                setupSelections[id]?.stamp = nil
            }
            if let devURL = deviceSelection?.url.standardizedFileURL.path, removed.contains(devURL) {
                deviceSelection = nil
            }
            for path in removed { ipaStatuses[URL(fileURLWithPath: path).standardizedFileURL] = nil }
            let remaining = downloadedIPAs.filter { !removed.contains($0.id) }
            if remaining.count != downloadedIPAs.count {
                downloadedIPAs = remaining
                DownloadedIPA.save(remaining)
            }
        }
        refreshIPAReferences()
        ipaFolderRevision += 1
        if failures.isEmpty {
            showCompletion("已将 \(removed.count) 份 IPA 移到废纸篓")
        } else {
            completionNotice = nil
            alertText = Core.trashFailureMessage(moved: removed.count, failures: failures)
        }
    }

    func refreshIPAReferences(periodic: Bool = false) {
        let setupFiles = setupSelections.values.compactMap { item in
            item.ipaPath.isEmpty ? nil : URL(fileURLWithPath: item.ipaPath)
        }
        let deviceFiles = deviceSelection.map { [$0.url] } ?? []
        let paths = downloadedIPAs.map(\.url) + manuallyAddedIPAs + recentIPAOutputs + inputIPAs + setupFiles + deviceFiles
        let selection = selectedIPAs
        let setup = setupSelections
        let pinnedDevice = deviceSelection
        let outputs = Set(recentIPAOutputs)
        references.refresh(Set(paths.map(\.standardizedFileURL)), periodic: periodic) { facts in
            if selection == selectedIPAs, selectedIPAs.discardChanged(facts) { selectionChangedNotice() }
            if let pinnedDevice, deviceSelection == pinnedDevice {
                let url = pinnedDevice.url.standardizedFileURL
                if let fact = facts[url], !pinnedDevice.stamp.matchesIPA(fact.stamp) {
                    deviceSelection = nil
                    if page == .device { selectionChangedNotice() }
                }
            }
            for (id, item) in setup where !item.ipaPath.isEmpty {
                guard setupSelections[id]?.ipaPath == item.ipaPath, setupSelections[id]?.stamp == item.stamp else { continue }
                let url = URL(fileURLWithPath: item.ipaPath).standardizedFileURL
                if let fact = facts[url], item.stamp?.matchesIPA(fact.stamp) != true {
                    setupSelections[id]?.ipaPath = ""
                    setupSelections[id]?.stamp = nil
                    if store.selected == id { selectionChangedNotice() }
                }
            }
            recentIPAOutputs.removeAll { outputs.contains($0) && facts[$0] == .missing }
        }
    }
    func pathRow(_ name: String, path: String, label: String, icon: String = "doc.zipper", action: @escaping ()->Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 18, weight: .light)).foregroundStyle(DeskAppearance.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: 11, weight: .medium))
                Text(path.isEmpty ? "尚未选择" : URL(fileURLWithPath: path).lastPathComponent)
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
            }
            Spacer(minLength: 10)
            Button(label, action: action).controlSize(.small)
        }.padding(12)
    }
    var operationIndicator: some View {
        HStack(spacing: 10) {
            Button { showOperationDetails.toggle() } label: {
                VStack(alignment: .trailing, spacing: 5) {
                    if let job = activeDownload {
                        Text(job.name + " · " + job.version + (job.versionID.isEmpty ? "" : " · " + job.versionID))
                            .fontWeight(.medium).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                    }
                    HStack(spacing: 8) {
                        Text(runner.title).lineLimit(1).help(runner.title)
                        if let ipaBatchPosition { Text(ipaBatchPosition).monospacedDigit() }
                        if let size = runner.downloadSize {
                            Text(size).monospacedDigit().lineLimit(1).layoutPriority(1)
                        }
                        if let percentage = runner.percentage {
                            Text(percentage).monospacedDigit().fontWeight(.semibold)
                                .contentTransition(reduceMotion ? .identity : .numericText()).animation(smooth, value: percentage)
                                .foregroundStyle(DeskAppearance.accent).fixedSize()
                        }
                    }
                    ProgressView(value: runner.progress)
                        .progressViewStyle(.linear).controlSize(.small)
                        .frame(width: runner.downloadSize == nil ? 142 : 220).accessibilityLabel("任务进度")
                        .animation(reduceMotion ? nil : .linear(duration: 0.18), value: runner.progress)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("打开操作详情")
            if !runner.privileged && !runner.saving {
                Button(action: runner.stop) { Image(systemName: "xmark.circle.fill").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).help("取消任务").accessibilityLabel("取消任务")
            }
        }.font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: 320, alignment: .trailing)
    }
    func showCompletion(_ title: String, detail: String? = nil, duration: TimeInterval = 5, symbol: String = "checkmark.circle.fill", file: URL? = nil) {
        let notice = OperationNotice(title: title, detail: detail, symbol: symbol, file: file)
        completionNotice = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            if completionNotice?.id == notice.id { completionNotice = nil }
        }
    }
    private func operationCompletion(_ notice: OperationNotice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: notice.symbol).foregroundStyle(DeskAppearance.accent)
                .accessibilityHidden(true)
            VStack(alignment: .trailing, spacing: 3) {
                Text(notice.title).font(.system(size: 11, weight: .medium))
                if let detail = notice.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(detail)
                }
            }
            if let file = notice.file {
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    .buttonStyle(.link).fixedSize()
            }
        }.frame(maxWidth: 332, alignment: .trailing)
    }
    func dismissDiagnosticAlert() {
        alertText = nil
        store.error = nil
        accountToLogin = nil
        appStoreAcquisitionURL = nil
    }
    func exportDiagnostic(_ detail: String) {
        let report = runner.diagnosticReport(detail: detail)
        let panel = NSSavePanel()
        panel.title = "导出诊断"
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "UnfairPlay-diagnostic.txt"
        panel.directoryURL = defaultDownloadFolder
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try Data(report.utf8).write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            let warning = NSAlert()
            warning.alertStyle = .warning
            warning.messageText = "诊断导出失败"
            warning.informativeText = error.localizedDescription
            warning.addButton(withTitle: "好")
            warning.runModal()
        }
    }
    func showOperationFailure(_ title: String) {
        guard !runner.cancelled else { return }
        alertText = Core.operationError(title: title, hint: runner.hint, output: runner.output)
    }
    func addAppleID() {
        let email = newAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return }
        if let existing = store.profile(for: email) {
            store.selected = existing.id
            if existing.appleID == nil || existing.loginCleared == true || requiresLogin(existing.id) { pendingLogin = existing }
            else { noticeText = "此 ID 已存在，已切换到原账户档案。" }
            showAddID = false; newAppleID = ""; profileName = ""
            return
        }
        guard let account = store.add(label.isEmpty ? email : label, requestedAppleID: email) else { showAddID = false; return }
        pendingLogin = account
        showAddID = false; profileName = ""; newAppleID = ""
    }

    private func submitProfileRename(_ account: Profile) {
        let next = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return }
        renamingProfile = nil
        renameDraft = ""
        do {
            try store.rename(account.id, to: next)
            if account.name != next {
                showCompletion("显示名称已更新", detail: next, duration: 3)
            }
        } catch {
            alertText = error.localizedDescription
        }
    }
    func login(_ account: Profile) {
        run("ipatool", ["auth", "login"], "正在登录“\(account.name)”", accountID: account.id)
    }
    func run(_ name: String, _ args: [String], _ title: String, privileged: Bool = false, accountID: UUID? = nil, holdsCompletion: Bool = false, suppressFailureAlert: Bool = false, done: ((Bool)->Void)? = nil) {
        operationAccount = store.profiles.first { $0.id == (accountID ?? store.selected) }?.name ?? ""
        guard name == "ipatool" else {
            guard store.canUseSelected else { alertText = "当前账户配置不可用或删除尚未完成。"; done?(false); return }
            runner.launch(tool(name), args, title: title, privileged: privileged, holdsCompletion: holdsCompletion) { ok in
                if !ok && !suppressFailureAlert { showOperationFailure(title) }
                done?(ok)
            }
            return
        }
        guard let id = accountID ?? store.selected, let account = store.profiles.first(where: { $0.id == id }), store.storageReady else {
            alertText = "账户配置不可用，请先修复配置或选择账户。"; done?(false); return
        }
        let revoke = args.starts(with: ["auth", "revoke"])
        guard account.deletionPending != true || revoke else { alertText = "此档案的删除尚未完成，请继续删除。"; done?(false); return }
        let prefix = ["--profile", id.uuidString, "--format", "json"]
        var arguments = args
        let login = args.starts(with: ["auth", "login"])
        if login, let email = account.appleID ?? account.requestedAppleID {
            if let index = arguments.firstIndex(of: "--email"), index + 1 < arguments.count { arguments[index + 1] = email }
            else { arguments += ["--email", email] }
        }
        if (arguments.first == "download" || arguments.first == "get-version-metadata"), let email = account.appleID { arguments += ["--expected-account", email] }
        if revoke { SessionKeyChannel.forget(id) }
        runner.launch(tool("ipatool"), prefix + arguments, title: title, holdsCompletion: holdsCompletion, sessionAccount: id, deletingSession: revoke) { ok in
            guard ok else {
                let error = runner.output.lowercased()
                if error.contains("prepare authentication components") || error.contains("认证组件准备失败") {
                    components.finish(success: false, cancelled: runner.cancelled, hint: runner.hint)
                }
                if error.contains("encrypted account session failed authentication") { SessionKeyChannel.forget(id) }
                let licenseRejected = error.contains("free app license rejected after sign-in refresh")
                let missingSession = Core.isMissingSession(in: error)
                let needsLogin = missingSession || (!licenseRejected && (error.contains("auth code is required") ||
                    error.contains("password token is expired") || error.contains("failed to refresh apple login") ||
                    error.contains("store amd state is not provisioned") || error.contains("returned no store amd proof") ||
                    error.contains("session expired") || error.contains("account session was cleared") ||
                    error.contains("download account does not match") || error.contains("account does not match selected profile")))
                if !runner.cancelled && needsLogin {
                    verifiedAccounts[id] = nil
                    accountsNeedingLogin.insert(id)
                }
                // Even if the user cancelled a subsequent download step, an earlier
                // session refresh or CountryMismatch correction already committed to
                // session-v1.enc must be mirrored into profiles.json and the UI.
                do {
                    if try store.bindRefreshedSession(id, in: runner.output) {
                        if !needsLogin { noteVerified(id) }
                        if store.selected == id { syncAccountRegion() }
                    }
                } catch {
                    runner.markDiagnosticFailure("账户身份校验未通过", detail: error.localizedDescription)
                    alertText = error.localizedDescription; runner.title = "账户身份校验未通过"; done?(false); return
                }
                if args.first != "get-version-metadata" {
                    let termsRequired = !runner.cancelled && error.contains("accepting updated app store terms")
                    if termsRequired {
                        promptTermsAcceptance(account)
                    } else {
                        if !runner.cancelled && args.first == "download" && needsLogin { accountToLogin = account }
                        showOperationFailure(title)
                    }
                }
                done?(false); return
            }
            if login {
                do {
                    guard let email = Core.email(in: runner.output) else { throw DeskError("未能验证登录账户身份，请查看输出后重试。") }
                    let sf = Core.storeFront(in: runner.output)
                    let sfCountry = Core.storeFrontCountry(in: runner.output)
                    try store.bindIdentity(id, email: email, storeFront: sf, storeFrontCountry: sfCountry)
                    noteVerified(id)
                    if store.selected == id {
                        catalog.updateAccountCountry(store.selectedProfile?.storeFront, afterLogin: true)
                    }
                    catalog.clearPurchaseStatus(for: id)
                    if store.selected == id {
                        components.finish(success: true)
                        showCompletion("登录成功", detail: email)
                    }
                } catch {
                    runner.markDiagnosticFailure("账户身份校验未通过", detail: error.localizedDescription)
                    alertText = error.localizedDescription; runner.title = "账户身份校验未通过"; done?(false); return
                }
            } else if let email = Core.email(in: runner.output) {
                do {
                    let sf = Core.storeFront(in: runner.output)
                    let sfCountry = Core.storeFrontCountry(in: runner.output)
                    try store.bindIdentity(id, email: email, storeFront: sf, storeFrontCountry: sfCountry)
                    noteVerified(id)
                    if store.selected == id { syncAccountRegion() }
                } catch {
                    runner.markDiagnosticFailure("账户身份校验未通过", detail: error.localizedDescription)
                    alertText = error.localizedDescription; runner.title = "账户身份校验未通过"; done?(false); return
                }
            }
            done?(true)
        }
    }
    func clearLogin(_ account: Profile) {
        run("ipatool", ["auth", "revoke"], "正在清除“\(account.name)”的登录信息", accountID: account.id) { ok in
            guard ok else { return }
            let sessionDir = store.root.appendingPathComponent("Sessions/\(account.id.uuidString.lowercased())")
            let cookies = sessionDir.appendingPathComponent("cookies")
            let cookiesLock = sessionDir.appendingPathComponent("cookies.lock")
            do {
                try store.markLoginCleared(account.id)
                syncAccountRegion()
                if try Core.fileStamp(sessionDir) != nil {
                    try Core.ordinaryDirectory(sessionDir)
                    for item in [cookies, cookiesLock] where try Core.fileStamp(item) != nil {
                        try FileManager.default.removeItem(at: item)
                    }
                }
                runner.title = "“\(account.name)”的登录信息已清除"
                clearLoginAccount = account
                accountsNeedingLogin.remove(account.id)
                verifiedAccounts[account.id] = nil
                noticeText = "“\(account.name)”的登录凭据和 Cookie 已清除，模型仍然保留。现在重新登录吗？"
            } catch {
                runner.markDiagnosticFailure("清理 Cookie 失败", detail: error.localizedDescription)
                alertText = "登录凭据已清除，但 Cookie 清理失败：\(error.localizedDescription)"
            }
        }
    }
    func deleteModel(_ account: Profile) {
        guard !runner.busy, store.profiles.contains(where: { $0.id == account.id && $0.deletionPending != true }) else { return }
        let directory = store.root.appendingPathComponent("Models/\(account.id.uuidString)")
        Task { @MainActor in
            let outcome = await runner.fileWork("正在删除模型…") { try Core.recycleModels(in: directory) }
            store.refreshModel(force: true)
            store.refreshLegacyCount()
            switch outcome {
            case .success(let removed):
                noticeText = removed ? "“\(account.name)”的模型已移到废纸篓。登录信息仍然保留，可重新初始化或导入模型。" : "当前账户没有可删除的模型。"
            case .failure(let error): alertText = "删除模型失败：\(error.localizedDescription)"
            }
        }
    }
    func deleteAccount(_ account: Profile) {
        guard !runner.busy, store.profiles.contains(where: { $0.id == account.id }) else { return }
        run("ipatool", ["auth", "revoke"], "正在删除“\(account.name)”账户档案", accountID: account.id, holdsCompletion: true) { ok in
            Task { @MainActor in
                defer { runner.finishCompletion() }
                guard ok else { return }
                do {
                    try store.markDeleting(account.id)
                    let root = store.root
                    try await runner.fileWork("正在清理账户数据…") { try Core.removeAccountData(account.id, root: root) }.get()
                    try store.remove(account)
                    for index in downloadedIPAs.indices where downloadedIPAs[index].accountID == account.id {
                        downloadedIPAs[index].accountID = nil
                    }
                    DownloadedIPA.save(downloadedIPAs)
                    accountToLogin = nil
                    clearLoginAccount = nil
                    catalog.clearPurchaseStatus(for: account.id)
                    accountsNeedingLogin.remove(account.id)
                    verifiedAccounts[account.id] = nil
                    setupSelections.removeValue(forKey: account.id)
                    runner.log = ""; runner.currentLine = ""; runner.output = ""; operationAccount = ""
                    runner.title = "“\(account.name)”账户档案已删除"
                    noticeText = "“\(account.name)”的账户档案、登录信息、会话目录、模型目录和关联报告已彻底删除。"
                } catch {
                    runner.markDiagnosticFailure("清理账户数据失败", detail: error.localizedDescription)
                    store.objectWillChange.send()
                    alertText = "该账户的登录凭据已清除，但档案删除未完成：\(error.localizedDescription)\n部分数据可能已清理，请检查后重试。"
                }
            }
        }
    }
    func chooseIPA(in folder: URL? = nil, _ done: (URL)->Void) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]; panel.canChooseDirectories = false
        panel.directoryURL = folder
        if panel.runModal() == .OK, let url = panel.url { done(url) }
    }
    func chooseApp() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.applicationBundle]; panel.directoryURL = URL(fileURLWithPath: "/Applications"); panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { appPath = url.path }
    }
    func importModel() {
        guard !runner.busy else { return }
        guard let dest = store.profileURL, store.canUseSelected, let accountID = store.selected else { noticeText = "请先选择可用账户。"; return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let root = store.root
        Task { @MainActor in
            let prepared = await runner.fileWork("正在准备导入模型…") {
                let stage = try WorkStage.create(beside: root.appendingPathComponent("import.ipa"), root: root, accountID: accountID)
                do {
                    for file in try Core.modelFiles(source, requirePrivatePermissions: false) {
                        let target = stage.directory.appendingPathComponent(file.lastPathComponent)
                        try FileManager.default.copyItem(at: file, to: target)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                    }
                    return stage
                } catch { try? stage.cleanup(); throw error }
            }
            switch prepared {
            case .failure(let error): alertText = error.localizedDescription
            case .success(let stage):
                run("modelcheck", ["--model", stage.directory.path], "正在校验待导入模型", holdsCompletion: true, suppressFailureAlert: true) { ok in
                    let output = runner.output
                    Task { @MainActor in
                        defer { runner.finishCompletion() }
                        guard ok else {
                            let cleaned = await runner.fileWork("正在清理临时文件…", preserveFailure: true) {
                                try stage.cleanup()
                            }
                            store.refreshModel(force: true)
                            showOperationFailure("正在校验待导入模型")
                            if case .failure(let cleanupError) = cleaned {
                                let message = "临时文件清理失败：\(cleanupError.localizedDescription)"
                                runner.markDiagnosticFailure("临时文件清理失败", detail: message)
                                alertText = alertText.map { $0 + "\n\n" + message } ?? message
                            }
                            return
                        }
                        let eligible = store.selected == accountID && store.canUseSelected
                        let imported = await runner.fileWork("正在完成模型导入…") {
                            do {
                                guard eligible else { throw DeskError("账户已切换或不可修改，已取消导入。") }
                                let json = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
                                guard (json?["checks"] as? [String: Any])?["model_valid"] as? Bool == true else { throw DeskError("模型完整性校验失败，未导入文件。") }
                                try Core.installModels(stage.directory, to: dest)
                            } catch { try? stage.cleanup(); throw error }
                            try stage.cleanup()
                        }
                        store.refreshModel(force: true)
                        switch imported {
                        case .success: showCompletion("模型已导入")
                        case .failure(let error): alertText = error.localizedDescription
                        }
                    }
                }
            }
        }
    }
    var defaultDownloadFolder: URL {
        if !downloadDirectoryPath.isEmpty {
            return URL(fileURLWithPath: downloadDirectoryPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }
    @discardableResult
    func chooseDefaultDownloadFolder(message: String = "选择保存 IPA 的默认文件夹。") -> URL? {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.directoryURL = defaultDownloadFolder
        picker.message = message
        picker.prompt = "设为默认"
        guard picker.runModal() == .OK, let folder = picker.url else { return nil }
        downloadDirectoryPath = folder.path
        refreshIPAReferences()
        ipaFolderRevision += 1
        return folder
    }
    func downloadDirectory() -> URL? {
        let folder = defaultDownloadFolder
        var isDirectory = ObjCBool(false)
        if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return folder
        }
        return chooseDefaultDownloadFolder(message: "当前默认下载文件夹不可用，请选择新的默认文件夹。")
    }
    func download() {
        guard !runner.busy, let id = Core.appID(appLink), canDownload, catalog.validVersion,
              !catalog.isWaitingForAppName(id), let folder = downloadDirectory(), let accountID = store.selected else { return }
        let app = catalog.app(for: id)
        let appName = app?.name ?? "应用"
        let paid = app?.priceText != nil
        let noUpdate = preventAppStoreUpdates
        let direct = saveIPAsDirectly
        let selectedVersion = catalog.selectedVersion
        let knownVersion = selectedVersion.isEmpty ? app?.version : (catalog.details[selectedVersion]?.displayVersion ?? catalog.versions.first { $0.id == selectedVersion }?.version)
        let suggestedVersion = DownloadedIPA.versionForFilename(knownVersion, versionID: selectedVersion)
        let filename = DownloadedIPA.filename(for: appName, noUpdate: noUpdate, version: suggestedVersion)
        do {
            let destination: Core.OutputTarget
            if direct {
                destination = try DownloadedIPA.unusedTarget(named: filename, in: folder)
            } else {
                let panel = NSSavePanel()
                panel.directoryURL = folder
                panel.nameFieldStringValue = filename
                panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
                guard panel.runModal() == .OK, let target = panel.url else { return }
                destination = try Core.OutputTarget(target)
            }
            let stage = try WorkStage.create(beside: destination.url, root: store.root, accountID: accountID)
            let acquisition = paid ? [] : ["--purchase"]
            let updateOptions = noUpdate ? ["--no-update"] : []
            let arguments = ["download", "--app-id", id, "--output", stage.ipa.path] + acquisition + updateOptions + catalog.versionArguments
            completionNotice = nil
            activeDownload = ActiveDownload(id: id, name: appName,
                version: knownVersion ?? (selectedVersion.isEmpty ? "最新版" : "指定版本"),
                versionID: selectedVersion, directory: destination.url.deletingLastPathComponent(), noUpdate: noUpdate)
            run("ipatool", arguments, "正在下载 IPA", holdsCompletion: true) { ok in
                if !ok && !runner.cancelled && runner.title != "账户身份校验未通过" {
                    let error = runner.output.lowercased()
                    if paid && error.contains("license is required") {
                        catalog.recordPurchaseStatus(.unowned, for: id, accountID: accountID)
                    } else if !paid && (error.contains("license is required") || error.contains("free app license rejected after sign-in refresh")) {
                        let accountRegion = DownloadCatalog.country(forStoreFront: store.profiles.first { $0.id == accountID }?.storeFront)
                        appStoreAcquisitionURL = URL(string: "https://apps.apple.com/\(accountRegion.lowercased())/app/id\(id)")
                    }
                }
                Task { @MainActor in
                    var savedFile: URL?
                    defer {
                        activeDownload = nil
                        do {
                            try stage.cleanup()
                            if let savedFile {
                                showCompletion("IPA 已下载", detail: savedFile.lastPathComponent, duration: 8, file: savedFile)
                            }
                        }
                        catch {
                            let message = "临时目录清理失败：\(error.localizedDescription)"
                            runner.markDiagnosticFailure("临时目录清理失败", detail: message)
                            alertText = alertText.map { $0 + "\n\n" + message } ?? message
                        }
                        runner.finishCompletion()
                    }
                    guard ok else { return }
                    runner.recordStage("正在读取 IPA 信息")
                    let scanned = await IPAStatusScanner.read([stage.ipa], cached: [:])[stage.ipa]
                    let metadata = scanned?.metadata
                    do {
                        let actualVersion = DownloadedIPA.versionForFilename(metadata?.version, versionID: "") ?? suggestedVersion
                        let target = direct ? try DownloadedIPA.unusedTarget(named: DownloadedIPA.filename(for: appName, noUpdate: noUpdate, version: actualVersion), in: folder) : destination
                        if let saved = await saveCompletedIPA(stage.ipa, destination: target) {
                            if paid { catalog.recordPurchaseStatus(.owned, for: id, accountID: accountID) }
                            let entry = DownloadedIPA(url: saved, appName: appName, accountID: accountID, appID: id,
                                                      version: actualVersion, bundleID: metadata?.bundleID ?? app?.bundleID, stamp: try? Core.fileStamp(saved))
                            downloadedIPAs.removeAll { $0.id == entry.id }
                            downloadedIPAs.insert(entry, at: 0)
                            DownloadedIPA.save(downloadedIPAs)
                            refreshIPAReferences()
                            let file = saved.standardizedFileURL
                            if let scanned, let stamp = try? Core.fileStamp(saved) {
                                ipaStatuses[file] = scanned.saved(at: file, stamp: stamp)
                            } else {
                                ipaStatuses.removeValue(forKey: file)
                            }
                            ipaFolderRevision += 1
                            savedFile = saved
                        }
                    } catch {
                        runner.markDiagnosticFailure("保存下载文件失败", detail: error.localizedDescription)
                        alertText = error.localizedDescription
                    }
                }
            }
        } catch { alertText = error.localizedDescription }
    }
    func showIPAReport(_ file: URL) {
        let root = store.root
        Task { @MainActor in
            do {
                let report = try await Task.detached(priority: .userInitiated) { try IPASavedReport.find(for: file, root: root) }.value
                if !runner.canReply { selectedReport = report }
            }
            catch { noticeText = error.localizedDescription }
        }
    }
    @MainActor func saveCompletedIPA(_ temporary: URL, destination: Core.OutputTarget, protecting input: URL? = nil) async -> URL? {
        var destination = destination
        while true {
            let chosen = destination
            let outcome = await runner.saveFile { try chosen.commit(temporary, protecting: input) }
            switch outcome {
            case .success: return chosen.url
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = "结果已完成，但未能保存"
                alert.informativeText = "\(error.localizedDescription)\n可选择其他位置，无需重新处理。"
                alert.addButton(withTitle: "另存为…")
                alert.addButton(withTitle: "放弃结果")
                guard alert.runModal() == .alertFirstButtonReturn else {
                    runner.abandonSave()
                    return nil
                }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = destination.url.lastPathComponent
                panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
                if panel.runModal() == .OK, let url = panel.url {
                    do { destination = try Core.OutputTarget(url) }
                    catch {
                        let warning = NSAlert()
                        warning.alertStyle = .warning
                        warning.messageText = "无法使用所选保存位置"
                        warning.informativeText = error.localizedDescription
                        warning.addButton(withTitle: "好")
                        warning.runModal()
                    }
                }
            }
        }
    }
    func setup() {
        guard !runner.busy, store.canUseSelected, let model = store.profileURL, let accountID = store.selected else { return }
        refreshIPAReferences()
        guard !appPath.isEmpty, !setupIPA.isEmpty else { return }
        let app = appPath
        let source = URL(fileURLWithPath: setupIPA)
        guard let expected = setupSelections[accountID]?.stamp else { selectionChangedNotice(); return }
        let root = store.root
        Task { @MainActor in
            let prepared = await runner.fileWork("正在准备初始化 IPA…") {
                try Core.privateDirectory(model)
                guard FileManager.default.fileExists(atPath: app) else { throw DeskError("所选应用已不存在，请重新选择。") }
                let input = source.resolvingSymlinksInPath()
                guard expected.matchesIPA(IPAFileFact.readable(source).stamp), expected.matchesIPA(try Core.fileStamp(input)) else {
                    throw DeskError("选择的 IPA 已变化或不可读，请重新选择。")
                }
                // The main app can read the chosen file under its own macOS privacy permissions.
                // The privileged helper opens only the private copy, outside Downloads/Desktop.
                let stage = try WorkStage.create(beside: root.appendingPathComponent("setup.ipa"), root: root, accountID: accountID)
                do {
                    try FileManager.default.copyItem(at: input, to: stage.ipa)
                    guard expected.matchesIPA(IPAFileFact.read(source).stamp) else {
                        throw DeskError("复制期间文件发生变化，请重新选择。")
                    }
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.ipa.path)
                    return stage
                } catch {
                    try? stage.cleanup()
                    throw error
                }
            }
            switch prepared {
            case .failure(let error):
                if Core.isFilePermissionError(error) {
                    alertText = "UnfairPlay 无法读取所选 IPA。请重新选取文件，或在「系统设置 → 隐私与安全性 → 文件与文件夹」允许 UnfairPlay 访问它所在的文件夹。\n\n\(error.localizedDescription)"
                } else {
                    alertText = "无法准备初始化 IPA：\(error.localizedDescription)"
                }
            case .success(let stage):
                run("authorize", ["setup", "--app", app, "--ipa", stage.ipa.path, "--model-dir", model.path], "等待系统授权并初始化", privileged: true) { ok in
                    do { try stage.cleanup() } catch {
                        let message = "临时 IPA 清理失败：\(error.localizedDescription)"
                        runner.markDiagnosticFailure("临时 IPA 清理失败", detail: message)
                        alertText = alertText.map { $0 + "\n\n" + message } ?? message
                    }
                    store.refreshModel(force: true)
                    if ok {
                        if Core.hasModel(model) { showCompletion("模型已初始化") }
                        else {
                            runner.markDiagnosticFailure("模型基本检查未通过", detail: "模型基本检查未通过，请查看模型状态。")
                            alertText = "模型基本检查未通过，请查看模型状态。"
                        }
                    }
                }
            }
        }
    }

}

private struct DiagnosticAlertSheet: View {
    let detail: String
    let safeDetail: String
    let appStoreURL: URL?
    let reloginAccount: Profile?
    let exportDiagnostic: () -> Void
    let openAppStore: (URL) -> Void
    let relogin: (Profile) -> Void
    let dismiss: () -> Void
    @ViewState private var copied = false

    var body: some View {
        VStack(spacing: 14) {
            DeskSheetHeader(symbol: "exclamationmark.triangle", title: "操作提示",
                            message: "下方显示原始错误。复制和导出时会隐藏敏感信息。")
            ScrollView {
                Text(detail)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .frame(minHeight: 72, maxHeight: 220)
            .deskCard(cornerRadius: 10)
            HStack(spacing: 10) {
                Button("导出诊断…", action: exportDiagnostic)
                Button(copied ? "已复制" : "复制脱敏详情") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(safeDetail, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
                Spacer(minLength: 12)
                if let url = appStoreURL {
                    Button("好", role: .cancel, action: dismiss).keyboardShortcut(.cancelAction)
                    Button("在 App Store 获取") { openAppStore(url) }
                        .buttonStyle(DeskPrimaryButtonStyle(compact: true))
                        .keyboardShortcut(.defaultAction)
                } else if let account = reloginAccount {
                    Button("稍后", role: .cancel, action: dismiss).keyboardShortcut(.cancelAction)
                    Button("重新登录") { relogin(account) }
                        .buttonStyle(DeskPrimaryButtonStyle(compact: true))
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("好", action: dismiss)
                        .buttonStyle(DeskPrimaryButtonStyle(compact: true))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 528)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { DeskAppearance.apply(UserDefaults.standard.string(forKey: "deskAppearance") ?? "system"); NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let active = Array(Runner.active.values)
        guard !active.isEmpty else { return .terminateNow }
        if active.allSatisfy(\.background) {
            active.forEach { $0.stop() }; waitForWorkers(); return .terminateLater
        }
        let alert = NSAlert()
        if active.contains(where: { $0.privileged || $0.saving }) {
            alert.messageText = "任务仍在运行"; alert.informativeText = "请等待初始化或文件处理完成后退出。"; alert.addButton(withTitle: "返回"); alert.runModal(); return .terminateCancel
        }
        alert.messageText = "任务仍在运行，是否取消后退出？"
        alert.informativeText = "软件会等待子任务停止并清理临时文件后退出。"
        alert.addButton(withTitle: "返回"); alert.addButton(withTitle: "取消任务并退出")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        active.forEach { $0.stop() }
        waitForWorkers()
        return .terminateLater
    }
    func waitForWorkers() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if Runner.active.isEmpty { NSApp.reply(toApplicationShouldTerminate: true) }
            else { self.waitForWorkers() }
        }
    }

}

#if !DESK_TESTING
struct UnfairPlayDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("UnfairPlay", id: "main") { ContentView() }
            .windowStyle(.hiddenTitleBar).defaultSize(width: 1080, height: 760)
            .commands {
                CommandGroup(replacing: .newItem) {}
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates") {
                        NotificationCenter.default.post(name: .checkDeskUpdates, object: nil)
                    }
                }
            }
    }
}
@main struct DeskMain {
    @MainActor static func main() {
        guard CommandLine.arguments.contains("--self-check") else { UnfairPlayDeskApp.main(); return }
        do {
            try Core.verifyBundle()
            let tools = Bundle.main.resourceURL!.appendingPathComponent("Tools")
            func check(_ name: String, args: [String], expected: Int32) throws -> String {
                let process = Process(); process.executableURL = tools.appendingPathComponent("worker")
                process.arguments = ["--parent", String(getpid()), tools.appendingPathComponent(name).path] + args
                let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
                try process.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
                guard process.terminationStatus == expected else { throw DeskError("内置工具自检失败：\(name)") }
                return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            _ = try check("lan-share", args: ["-h"], expected: 0)
            _ = try check("ios-sync", args: ["-h"], expected: 0)
            let version = try check("ipatool", args: ["--version"], expected: 0)
            _ = try check("unfairplay", args: ["decrypt", "--help"], expected: 0)
            _ = try check("unfairplay", args: ["convert-ipa-c1f2", "--help"], expected: 0)
            _ = try check("modelcheck", args: ["--help"], expected: 0)
            _ = try check("authorize", args: [], expected: 2)
            print("PASS: signed application resources, worker supervision, ipatool version \(version), decryption CLI, authorization argument rejection")
        } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
    }
}
#endif
