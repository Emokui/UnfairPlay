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
    @ViewState var deviceLibrary = DeviceIPALibraryState()
    @ViewState var draggingDeviceIPA = false
    @AppStorage("autoSyncBeforeDeviceInstall") var autoSyncBeforeDeviceInstall = false
    @AppStorage("airfairProvider") var airfairProviderRaw = AirFairProvider.i4.rawValue
    @AppStorage("airfairPrivacyAccepted") var airfairPrivacyAccepted = false
    @AppStorage("airfairPrivacyAcceptedI4") var airfairPrivacyAcceptedI4 = false
    @AppStorage("keepConvertedC1F2IPA") var keepConvertedC1F2IPA = true

    var activeAirFairProvider: AirFairProvider {
        get { AirFairProvider(rawValue: airfairProviderRaw) ?? .i4 }
        nonmutating set { airfairProviderRaw = newValue.rawValue }
    }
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
    @ViewState var pendingDownloadShare: LANItem?
    @ViewState var trashRequest: TrashRequest?
    @ViewState var movingIPAStamps: [String: TrashMovement] = [:]
    @ViewState var fileActions = FileActionRequests()
    @ViewState var deviceObservedFiles: [URL: IPAFileFact] = [:]
    @ViewState var confirmationPrompt: DeskConfirmationPrompt?
    @ViewState var showDownloads = false
    @StateObject var references = IPAReferenceMonitor()
    var downloadedIPAs: [DownloadedIPA] { store.downloadHistory.entries }
    @AppStorage("fallbackIPADownloadDirectory") var downloadDirectoryPath = ""
    @ViewState var ipaFolderRevision = 0
    @ViewState var appLink = ""
    @ViewState var activeDownload: ActiveDownload?
    @ViewState var versionFilter = ""
    @ViewState var versionDraft = ""
    @ViewState var resultFocusID: Int64?
    @ViewState var resultScrollID: Int64?
    @ViewState var appLookupRetry = 0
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
    @ViewState private var pendingSetupIPA: SetupIPARequest?
    @ViewState private var setupSelections: [UUID: ModelSetupSelection] = [:]
    @ViewState var selectedIPAs = IPASelection()
    @ViewState var imports = IPAImportQueue()
    @ViewState var hasHiddenSelection = false
    @ViewState var visibleDecryptFiles: Set<URL>?
    var inputIPAs: [URL] { selectedIPAs.files }
    var manuallyAddedIPAs: [URL] {
        get { store.manualIPAs }
        nonmutating set { store.setManualIPAs(newValue) }
    }
    @AppStorage("saveIPAsDirectly") var saveIPAsDirectly = false
    @ViewState var selectedReport: IPASavedReport?
    @ViewState var showOperationDetails = false
    @ViewState var ipaStatuses: [URL: IPAStatusEntry] = [:]
    @ViewState var folderListings: [URL: Result<[URL], Error>] = [:]
    @ViewState var recentIPAOutputs: [URL] = []
    @ViewState var ipaBatchPosition: String?
    @ViewState var operationAccount = ""
    @ViewState private(set) var diagnosticAlert: AlertDiagnostic?
    var alertText: String? {
        get { diagnosticAlert?.detail }
        nonmutating set {
            diagnosticAlert = newValue.map {
                let files = selectedIPAs.files + (deviceSelection.map { [$0.url] } ?? [])
                return .independent($0, names: store.profiles.map(\.name) + files.map(\.lastPathComponent))
            }
        }
    }
    var taskAlertText: String? {
        get { diagnosticAlert?.detail }
        nonmutating set { diagnosticAlert = newValue.map(runner.alertDiagnostic) }
    }
    func showBatchIssues(_ kind: IPABatchSummary, completed: Int, total: Int, cancelled: Bool, issues: [String]) {
        let sections = kind.sections(completed: completed, total: total, cancelled: cancelled, issues: issues)
        diagnosticAlert = runner.alertDiagnostic(sections: sections)
    }
    struct FileNotice {
        let text: String
        let trashID: UUID?
    }
    @ViewState private(set) var fileNotice: FileNotice?
    var noticeText: String? {
        get { fileNotice?.text }
        nonmutating set { fileNotice = newValue.map { FileNotice(text: $0, trashID: nil) } }
    }
    func reportTrashChange(_ request: TrashRequest) {
        guard trashRequest?.id == request.id else { return }
        fileNotice = FileNotice(text: Self.fileChangedMessage, trashID: request.id)
    }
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
    func chooseDownloadedSetupIPA(_ item: DownloadedIPA, fromDownloads: Bool = false) {
        guard !runner.busy, store.canUseSelected, let account = store.selected else { return }
        if fromDownloads {
            withVerifiedFile(item) { url, stamp in
                guard !runner.busy, store.canUseSelected, store.selected == account else { return }
                selectSetupIPA(url, for: account, expected: stamp)
                showDownloads = false
                page = .account
                showModelSetup = true
            }
            return
        }
        let request = SetupIPARequest(account: account)
        pendingSetupIPA = request
        Task { @MainActor in
            let verified = await item.verifiedFile()
            guard request.isCurrent(pendingSetupIPA, selected: store.selected) else { return }
            pendingSetupIPA = nil
            guard !runner.busy, store.canUseSelected,
                  page == .account, showModelSetup else { return }
            guard let stamp = verified.stamp, downloadedIPAs.contains(where: { $0.identity == item.identity }) else {
                noticeText = "\(verified.issue ?? "下载记录已变化")，请重新选择。"
                refreshIPAReferences()
                return
            }
            selectSetupIPA(item.url, for: account, expected: stamp)
        }
    }

    private func selectSetupIPA(_ url: URL, for id: UUID, expected: Core.FileStamp? = nil) {
        guard id == store.selected, store.canUseSelected else { return }
        pendingSetupIPA = nil
        let file = url.standardizedFileURL
        guard let stamp = expected ?? IPAFileFact.read(file).stamp else {
            noticeText = "所选文件不可用，请重新选择。"
            return
        }
        setupSelections[id, default: ModelSetupSelection()].ipaPath = file.path
        setupSelections[id]?.stamp = stamp
        refreshIPAReferences()
    }
    static let fileChangedMessage = "文件已变化或暂不可用，请核对后重新选择。"
    func selectionChangedNotice() {
        invalidateChangedTrash()
        noticeText = Self.fileChangedMessage
    }
    func selectedMetadata(_ file: URL) -> IPAMetadata? {
        let url = file.standardizedFileURL
        return ipaStatuses.pinnedEntry(for: url, stamp: selectedIPAs.stamps[url])?.metadata
    }
    var decryptableIPAs: [URL] { inputIPAs.filter { selectedMetadata($0)?.status != .clear } }
    var toolDir: URL { Bundle.main.resourceURL!.appendingPathComponent("Tools") }
    func tool(_ name: String) -> URL { toolDir.appendingPathComponent(name) }
    init(store: @autoclosure @escaping () -> Store = Store(),
         runner: @autoclosure @escaping () -> Runner = Runner(),
         initialPage: Page = .account,
         scanner: @autoclosure @escaping () -> DeviceScanner = DeviceScanner()) {
        _deviceScanner = StateObject(wrappedValue: scanner())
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
                            .lineLimit(1).truncationMode(.tail).help(subtitle)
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

    #if DESK_TESTING
    // Mount the window state without launching services, monitoring USB or
    // presenting live file panels. Lifecycle handlers below remain shared.
    var interactionMount: ((ContentView) -> Void)?
    var interactionSearch = false
    var testTrashMove: @Sendable (URL) throws -> Void = { _ in
        preconditionFailure("Interaction tests must inject a simulated move")
    }
    #endif

    private var startupWorkspace: some View {
        #if DESK_TESTING
        Color.clear.overlay {
            #if DESK_NATIVE_TRASH
            if page == .device { deviceView } else if page == .decrypt { decryptView }
            #else
            if interactionSearch { downloadView }
            #endif
        }.onAppear { interactionMount?(self) }
        #else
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
        #endif
    }

    private var activeWorkspace: some View {
        startupWorkspace
        .onChange(of: page) {
            if page != .decrypt { visibleDecryptFiles = nil }
            pendingSetupIPA = nil
            fileActions.cancel()
            trashRequest = nil
            selectedReport = nil
            pendingDownloadShare = nil
            if page != .device {
                deviceObservedFiles = [:]
                deviceLibrary = DeviceIPALibraryState()
            }
            showAccountMenu = false; showDownloads = false; showComponentDetails = false
            showUpdateDetails = false; showOperationDetails = false
            refreshIPAReferences()
        }
    }

    private var downloadRefreshInterval: Int {
        downloadedIPAs.isEmpty ? 0 : (showDownloads ? 2 : 30)
    }

    private var fileWorkspace: some View {
        activeWorkspace
        .onChange(of: downloadedIPAs.map(\.identity)) { refreshIPAReferences() }
        .task(id: downloadRefreshInterval) {
            let interval = downloadRefreshInterval
            guard interval > 0 else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                refreshIPAReferences(periodic: true)
            }
        }
        .task(id: trashRequest?.id) {
            if let request = trashRequest { await monitorTrash(request) }
        }
        .onChange(of: deviceLibrary.batch) { invalidateChangedTrash() }
        .onChange(of: selectedIPAs) {
            invalidateChangedTrash()
            fileActions.cancel(.report)
            refreshIPAReferences()
        }
        .onChange(of: hasHiddenSelection) {
            if hasHiddenSelection { invalidateHiddenTrash(on: .decrypt) }
        }
        .onChange(of: alertText) { if alertText != nil { fileActions.cancel(); selectedReport = nil; trashRequest = nil; confirmationPrompt = nil; renamingProfile = nil } }
        .onChange(of: store.error) { if store.error != nil { fileActions.cancel(); selectedReport = nil; trashRequest = nil; confirmationPrompt = nil; renamingProfile = nil } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            refreshIPAReferences()
            guard store.storageReady else { return }
            let root = store.root
            Task.detached(priority: .utility) {
                // Pending jobs remain registered if another volume is still offline.
                try? WorkStage.recover(root: root)
            }
        }
    }

    private var filePanels: some View {
        taskWorkspace
        .sheet(item: $lanItem) { LANShareSheet(item: $0) }
        .sheet(item: $selectedReport) { IPAReportView(report: $0) }
        .sheet(item: $trashRequest) { req in
            TrashConfirmationSheet(
                request: req,
                confirm: { performConfirmedTrash(req) },
                cancel: { cancelTrash(req) }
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
            if page == .device && !runner.busy { deviceScanner.refreshIfNeededOnFocus() }
        }
    }

    private var taskWorkspace: some View {
        fileWorkspace
        .onChange(of: runner.busy) {
            if !runner.busy { showOperationDetails = false; refreshSessions() }
            if runner.busy {
                showAccountMenu = false
                pendingSetupIPA = nil
                fileActions.cancel()
                trashRequest = nil
            }
            else {
                if store.selectedProfile?.storeFront == nil { syncAccountRegion() }
            }
        }
        .onChange(of: runner.componentsReady) {
            if runner.componentsReady { components.finish(success: true) }
        }
        .onChange(of: runner.canReply) {
            if runner.canReply { showDownloads = false; fileActions.cancel(); selectedReport = nil; trashRequest = nil; confirmationPrompt = nil; renamingProfile = nil; showOperationDetails = false }
        }
        .onChange(of: showDownloads) {
            if !showDownloads {
                fileActions.cancel(.download)
                pendingSetupIPA = nil
            }
        }
        .onChange(of: showModelSetup) { if !showModelSetup { pendingSetupIPA = nil } }
        .onChange(of: store.selected) {
            fileActions.cancel()
            pendingDownloadShare = nil
            trashRequest = nil
            selectedReport = nil
            pendingSetupIPA = nil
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
        .onChange(of: catalog.country) {
            if searchFocus == .results { searchFocus = nil }
            resultFocusID = nil
            resultScrollID = nil
            if page == .download { resumeCatalog() }
        }
        .onChange(of: store.selectedProfile?.storeFront) { syncAccountRegion() }
        .onChange(of: store.selectedProfile?.storeFrontCountry) { syncAccountRegion() }
        .onChange(of: canDownload) { syncAccountRegion() }
    }

    private var workspaceWithSheets: some View {
        filePanels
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
            if let diagnostic = diagnosticAlert ?? store.error.map({ .independent($0, names: store.profiles.map(\.name)) }) {
                DiagnosticAlertSheet(
                    detail: diagnostic.detail,
                    safeDetail: diagnostic.safeDetail,
                    appStoreURL: appStoreAcquisitionURL,
                    reloginAccount: accountToLogin,
                    exportDiagnostic: { exportDiagnostic(diagnostic.report) },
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
        #if DESK_TESTING && !DESK_NATIVE_TRASH
        taskWorkspace
        #else
        workspaceWithSheets
        #endif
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
                    Button { page = item } label: {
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
                        Text("系统").tag("system")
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
        profile.appleID != nil && profile.loginCleared != true && !profile.isDeletingInProgress
            && !requiresLogin(profile.id) && sessionStates[profile.id]?.usable == true
    }

    private func profileSessionWarning(_ profile: Profile) -> Bool {
        profile.isDeletingInProgress || requiresLogin(profile.id)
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

    private var accountSwitcherLabel: some View {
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

    var accountSwitcher: some View {
        HStack(spacing: 6) {
            Button { showAccountMenu.toggle() } label: {
                accountSwitcherLabel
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
                AccountScrollList {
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
        .frame(width: 218)
        .disabled(runner.busy || !store.storageReady)
    }
    var subtitle: String {
        switch page {
        case .account: "管理 Apple ID 与对应模型。"
        case .download: "查找应用，选择版本，保存到本机。"
        case .decrypt: "使用当前账户的模型处理 IPA。"
        case .device: "同步 i4 / 3u AirFair 设备授权，将加密 IPA 转换为 a775 / c1f2 永久签名并直装到 iOS 设备。"
        }
    }
    private var multiAccountOverviewBar: some View {
        HStack(spacing: 8) {
            ScrollViewReader { proxy in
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
                            .id(profile.id)
                            .help(profileSummary(profile))
                        }
                    }
                    .padding(.horizontal, 1)
                }
                .onChange(of: store.selected, initial: true) {
                    if let id = store.selected { proxy.scrollTo(id, anchor: .center) }
                }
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
            .fixedSize()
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
            highlights: ["账户档案、登录会话与其他账户的模型保留", "删除后需重新导入或初始化模型才能解密或将原始包转换为 a775 / c1f2"],
            confirmTitle: "移入废纸篓",
            destructive: true,
            action: { deleteModel(account) }
        )
    }

    private func recoverJobs(_ account: Profile) {
        recoverJobs(for: account)
    }

    private func recoverUnscopedJobs() {
        recoverJobs(for: nil)
    }

    private func recoverJobs(for account: Profile?) {
        guard !runner.busy, store.storageReady else { return }
        if let account {
            guard store.selected == account.id else { return }
        }
        let root = store.root
        let targetAccountID = account?.id
        let ownerLabel = account.map { "“\($0.name)”" } ?? "未绑定账户"
        Task { @MainActor in
            defer {
                store.refreshPendingReportsCount()
                store.refreshUnscopedJobsCount()
            }
            do {
                let review = try await runner.fileWork("正在核对临时任务…") {
                    if let targetAccountID {
                        return try WorkStage.review(for: targetAccountID, root: root)
                    } else {
                        return try WorkStage.reviewUnscoped(root: root)
                    }
                }.get()
                if let targetAccountID {
                    guard store.selected == targetAccountID else { return }
                }
                let records = review.records
                if let warning = review.warning {
                    let alert = NSAlert()
                    alert.messageText = "部分临时任务需要手动核对"
                    alert.informativeText = warning
                    alert.addButton(withTitle: records.isEmpty ? "关闭" : "继续处理 \(records.count) 条任务")
                    alert.addButton(withTitle: "在 Finder 中显示")
                    if alert.runModal() == .alertSecondButtonReturn {
                        NSWorkspace.shared.activateFileViewerSelecting(review.damaged)
                        return
                    }
                    if records.isEmpty { return }
                }
                guard !records.isEmpty else {
                    noticeText = account == nil ? "当前没有未绑定账户的遗留临时任务。" : "当前账户没有待处理的临时任务。"
                    return
                }
                var resolved = 0
                var exported = 0
                for record in records {
                    let alert = NSAlert()
                    alert.messageText = record.isAwaitingUserSave ? "恢复\(ownerLabel)尚未保存的结果" : "处理\(ownerLabel)的临时任务"
                    let statusNote = record.isAwaitingUserSave
                        ? "此任务包含已生成但尚未保存到目标位置的 IPA 结果。可先将其导出保存，或选择清理临时目录。"
                        : "请选回原保存文件夹。核对磁盘、目录和任务标记后，只清理此任务的临时目录。磁盘离线时可先取消，重新连接后重试。"
                    alert.informativeText = "原位置\n\(record.path)\n\n\(statusNote)"
                    if record.isAwaitingUserSave {
                        alert.addButton(withTitle: "导出未保存结果…")
                    }
                    alert.addButton(withTitle: "定位原文件夹并清理…")
                    alert.addButton(withTitle: "取消")
                    alert.addButton(withTitle: "原目录已删除…")
                    let response = alert.runModal()
                    if record.isAwaitingUserSave && response == .alertFirstButtonReturn {
                        var locatedParent: URL?
                        if (try? Core.fileStamp(record.directory)) == nil {
                            let locate = NSOpenPanel()
                            locate.canChooseDirectories = true
                            locate.canChooseFiles = false
                            locate.message = "原保存文件夹当前不在原路径，请先定位包含该临时任务的文件夹。"
                            locate.prompt = "定位原文件夹"
                            guard locate.runModal() == .OK, let parent = locate.url else { return }
                            locatedParent = parent
                        }
                        let savePanel = NSSavePanel()
                        savePanel.directoryURL = defaultDownloadFolder
                        savePanel.nameFieldStringValue = record.suggestedExportFilename
                        savePanel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
                        guard savePanel.runModal() == .OK, let destURL = savePanel.url else { return }
                        guard !runner.busy else { return }
                        if let targetAccountID {
                            guard store.selected == targetAccountID else { return }
                        }
                        let chosenParent = locatedParent
                        let target = try Core.OutputTarget(destURL, forbidding: [record.directory])
                        let pub = try await runner.fileWork("正在导出未保存的临时结果…", privateFiles: [target.url]) {
                            try WorkStage.exportAwaitingSave(record, to: target, locatedParent: chosenParent, root: root)
                        }.get()
                        runner.protectDiagnosticFile(pub.url)
                        let committed = pub.url.standardizedFileURL
                        if !recentIPAOutputs.contains(committed) { recentIPAOutputs.append(committed) }
                        ipaFolderRevision += 1
                        exported += 1
                        resolved += 1
                        continue
                    }
                    let locateBtn: NSApplication.ModalResponse = record.isAwaitingUserSave ? .alertSecondButtonReturn : .alertFirstButtonReturn
                    let forgetBtn: NSApplication.ModalResponse = record.isAwaitingUserSave ? Int(NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1) == response.rawValue ? response : .init(rawValue: -1) : .alertThirdButtonReturn
                    let action: WorkStage.Recovery
                    if response == locateBtn {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.prompt = "核对并清理"
                        guard panel.runModal() == .OK, let parent = panel.url else { return }
                        action = .locate(parent)
                    } else if response == forgetBtn {
                        let confirm = NSAlert()
                        confirm.alertStyle = .warning
                        confirm.messageText = "确定原目录已永久删除？"
                        confirm.informativeText = "只解除这条任务登记。若目录仅被移动或磁盘离线，临时文件会保留在磁盘上，软件以后无法自动清理它们。"
                        confirm.addButton(withTitle: "取消")
                        confirm.addButton(withTitle: "仅解除登记")
                        guard confirm.runModal() == .alertSecondButtonReturn else { return }
                        action = .forgetMissing
                    } else {
                        return
                    }
                    guard !runner.busy else { return }
                    if let targetAccountID {
                        guard store.selected == targetAccountID else { return }
                    }
                    try await runner.fileWork("正在处理临时任务…") {
                        try WorkStage.resolve(record, account: targetAccountID, root: root, action: action)
                    }.get()
                    resolved += 1
                }
                let exportSuffix = exported > 0 ? "（其中已导出 \(exported) 份未保存结果）" : ""
                noticeText = "已处理 \(resolved) 条临时任务登记\(exportSuffix)。" + (account?.isDeletingInProgress == true ? "可从账户菜单继续删除档案。" : "")
            } catch { taskAlertText = error.localizedDescription }
        }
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
                defaultDownloadFolderCard
                unscopedJobsStatusBar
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
                        if let account = store.selectedProfile, !canDownload && !sessionCheckPending {
                            Button("继续登录") { login(account) }.disabled(!store.canUseSelected)
                        }
                        Button("更改显示名称…") {
                            if let account = store.selectedProfile {
                                renameDraft = account.name
                                renamingProfile = account
                            }
                        }
                        .disabled(!store.canUseSelected)
                        Divider()
                        Button("清除此账户登录…", role: .destructive) {
                            if let account = store.selectedProfile { promptClearLogin(account) }
                        }
                        .disabled(!store.canUseSelected || !canClearSelectedLogin)
                        Button("删除此账户档案…", role: .destructive) {
                            if let account = store.selectedProfile { promptDeleteAccount(account) }
                        }
                        Button("处理遗留临时任务…") {
                            if let account = store.selectedProfile { recoverJobs(account) }
                        }.disabled(!store.storageReady)
                        Button("处理未绑定账户的遗留任务…") {
                            recoverUnscopedJobs()
                        }.disabled(!store.storageReady)
                    } label: { Image(systemName: "ellipsis").frame(width: 20, height: 20) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("账户操作").accessibilityLabel("账户操作").disabled(runner.busy)
                }.padding(20).deskCard()
                if store.selectedProfile?.isDeletingInProgress == true {
                    Text("此档案删除未完成。如果保存文件夹已改名，请先从账户菜单处理遗留临时任务，再继续删除。")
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
                defaultDownloadFolderCard
                unscopedJobsStatusBar
                if let selectedID = store.selected {
                    let pendingCount = store.pendingReportsCount(for: selectedID)
                    let damagedFiles = store.damagedPendingReports(for: selectedID)
                    if pendingCount > 0 || !damagedFiles.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            if pendingCount > 0 {
                                HStack(spacing: 10) {
                                    Label("有 \(pendingCount) 份解密报告待归档", systemImage: "doc.badge.clock")
                                        .foregroundStyle(.orange)
                                    Spacer()
                                    Button("重试归档") { retryPendingAccountReports(selectedID) }
                                        .buttonStyle(.link)
                                        .disabled(runner.busy)
                                    Button("放弃") { discardPendingAccountReports(selectedID) }
                                        .buttonStyle(.link)
                                        .foregroundStyle(.secondary)
                                        .disabled(runner.busy)
                                }
                            }
                            if !damagedFiles.isEmpty {
                                HStack(spacing: 10) {
                                    Label("另有 \(damagedFiles.count) 份异常待归档文件需手动核对（放弃操作不会删除）", systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("查看异常文件") {
                                        NSWorkspace.shared.activateFileViewerSelecting(damagedFiles)
                                    }
                                    .buttonStyle(.link)
                                }
                            }
                        }.font(.caption)
                    }
                }
                if store.organizingReports {
                    ProgressView("正在核对旧报告归属…").controlSize(.small)
                } else if store.unresolvedReports > 0 {
                    HStack {
                        Text("\(store.unresolvedReports) 份旧报告待确认归属").foregroundStyle(.secondary)
                        Spacer()
                        Button("查看报告") { NSWorkspace.shared.open(store.root.appendingPathComponent("Reports")) }
                    }.font(.caption)
                }
            }
        }.disabled(!store.storageReady)
    }

    var defaultDownloadFolderCard: some View {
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
    }

    @ViewBuilder var unscopedJobsStatusBar: some View {
        if store.unscopedLegacyJobsCount > 0 {
            HStack(spacing: 10) {
                let message = store.unscopedAwaitingSaveCount > 0
                    ? "有 \(store.unscopedAwaitingSaveCount) 份未绑定账户的已完成结果尚未导出（共 \(store.unscopedLegacyJobsCount) 条任务）"
                    : "有 \(store.unscopedLegacyJobsCount) 条未绑定账户的遗留临时任务待处理"
                Label(message, systemImage: store.unscopedAwaitingSaveCount > 0 ? "tray.and.arrow.down.fill" : "clock.arrow.circlepath")
                    .foregroundStyle(store.unscopedAwaitingSaveCount > 0 ? .orange : .secondary)
                Spacer()
                Button(store.unscopedAwaitingSaveCount > 0 ? "导出或处理…" : "处理任务…") {
                    recoverUnscopedJobs()
                }
                .buttonStyle(.link)
                .disabled(runner.busy)
            }.font(.caption)
        } else if store.profiles.isEmpty {
            HStack {
                Text("本地转换等未绑定账户的任务可在此手动核对").foregroundStyle(.secondary)
                Spacer()
                Button("核对未绑定账户的遗留任务…") { recoverUnscopedJobs() }
                    .buttonStyle(.link)
                    .disabled(runner.busy)
            }.font(.caption)
        }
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
                    if pendingSetupIPA != nil { ProgressView().controlSize(.small).help("正在核对所选文件") }
                    if !candidates.isEmpty {
                        Menu("从已下载选择") {
                            ForEach(candidates.prefix(15)) { item in
                                Button("\(item.appName) (\(item.url.lastPathComponent))") {
                                    chooseDownloadedSetupIPA(item)
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                    Button("选择 IPA") {
                        guard let account = store.selected else { return }
                        pendingSetupIPA = nil
                        chooseIPA(in: defaultDownloadFolder) { selectSetupIPA($0, for: account) }
                    }.controlSize(.small)
                }.padding(12)
            }.background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 10))
            HStack(spacing: 12) {
                Text("需要管理员授权，已有模型会保留。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Button("授权并初始化", action: setup).buttonStyle(DeskPrimaryButtonStyle(compact: true))
                    .disabled(runner.busy || pendingSetupIPA != nil || !store.canUseSelected || appPath.isEmpty || setupIPA.isEmpty)
            }
        }
    }
    func folderListingBinding(for folder: URL) -> Binding<Result<[URL], Error>?> {
        let canonical = folder.standardizedFileURL
        return Binding(
            get: { folderListings[canonical] },
            set: { next in
                if let next {
                    folderListings[canonical] = next
                } else {
                    folderListings.removeValue(forKey: canonical)
                }
            }
        )
    }

    var manualEntries: ManualIPAEntries {
        ManualIPAEntries(files: Set(manuallyAddedIPAs), enabled: !runner.busy && store.canWriteRecords,
                         forget: forgetManualIPA)
    }

    func forgetManualIPA(_ url: URL) {
        let file = url.standardizedFileURL
        guard !runner.busy, store.canWriteRecords, manuallyAddedIPAs.contains(file) else { return }
        fileActions.cancel()
        imports.deselect([file])
        manuallyAddedIPAs.removeAll { $0 == file }
        selectedIPAs.remove([file])
        if deviceSelection?.url.standardizedFileURL == file { deviceSelection = nil }
        deviceLibrary.batch?.remove([file])
        let folder = defaultDownloadFolder.standardizedFileURL
        let listed = (try? folderListings[folder]?.get()) ?? []
        let stillListed = listed.contains(file) || ipaLibraryFiles.contains(file)
        if !stillListed { ipaStatuses[file] = nil }
        showCompletion(stillListed ? "已移除手动添加记录" : "已从列表移除",
                       detail: stillListed ? "原文件已保留，其他来源仍会显示" : "已保留磁盘上的原文件")
        refreshIPAReferences()
    }

    var ipaLibraryFiles: [URL] {
        let valid = downloadedIPAs.filter { $0.issue(in: references.facts) == nil }.map(\.url)
        return recentIPAOutputs + manuallyAddedIPAs.filter { references.facts[$0] != .missing } + valid
    }
    private var skippedFileSummary: some View {
        let clear = inputIPAs.count - decryptableIPAs.count
        let matched = inputIPAs.count - clear - c1f2EligibleSelectedIPAs.count
        return VStack(alignment: .leading, spacing: 2) {
            if clear > 0 { Text("\(clear) 份无需解密") }
            if matched > 0 { Text("\(matched) 份无需转换") }
        }
        .font(.caption).foregroundStyle(.secondary)
        .help("已符合当前目标格式的 IPA 会自动跳过。")
    }

    var decryptView: some View {
        let folder = defaultDownloadFolder.standardizedFileURL
        return VStack(alignment: .leading, spacing: 11) {
            IPAFolderList(
                folder: folder,
                revision: ipaFolderRevision,
                chosen: $selectedIPAs, imports: $imports, hasHiddenSelection: $hasHiddenSelection,
                visibleFiles: $visibleDecryptFiles,
                cachedListing: folderListingBinding(for: folder),
                changedSelection: selectionChangedNotice,
                additionalFiles: ipaLibraryFiles,
                manual: manualEntries,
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
                sendToDevice: { file, stamp in openInDevicePermasign(file, expected: stamp) },
                canTrash: store.canWriteRecords && !runner.busy,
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
                        Button("安装到设备…") {
                            if let file = inputIPAs.first {
                                openInDevicePermasign(file, expected: selectedIPAs.stamps[file])
                            }
                        }.controlSize(.small).disabled(inputIPAs.count != 1 || runner.busy)
                        Button("一键安装…") {
                            if let file = inputIPAs.first, let stamp = selectedIPAs.stamps[file] {
                                lanItem = LANItem(url: file, stamp: stamp)
                            }
                        }.controlSize(.small).disabled(inputIPAs.count != 1 || runner.busy)
                        Button("查看报告", action: showSelectedIPAReport)
                            .controlSize(.small).disabled(inputIPAs.count != 1 || selectedIPAs.stamps.count != 1)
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
                            Label("转为 \(activeAirFairProvider.profileTag) 永签", systemImage: "checkmark.seal")
                        }
                        .controlSize(.regular)
                        .disabled(!store.canWriteRecords || runner.busy || c1f2EligibleSelectedIPAs.isEmpty)
                        .help("保留原始加密与 Apple 签名，重个性化为 \(activeAirFairProvider.displayName) 永久签名 IPA（通道可在「设备与永签」切换）")
                        skippedFileSummary
                        Spacer()
                        Button("移到废纸篓（\(inputIPAs.count)）…", role: .destructive, action: trashSelectedIPAs)
                            .controlSize(.regular)
                            .disabled(!store.canWriteRecords || runner.busy || inputIPAs.isEmpty)
                            .help("将选中的 IPA 移到废纸篓")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .deskCard(cornerRadius: 12)
                .disabled(hasHiddenSelection || imports.pending)
                .help(hasHiddenSelection ? "请先显示全部并核对已选文件" : (imports.pending ? "请等待文件添加完成" : "对已选文件操作"))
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
    // All trash entry points must invalidate the same references before
    // the next refresh. Leave failed items and unrelated selections alone.
    func completeIPATrash(_ outcome: Runner.TrashOutcome) {
        let failures = outcome.failures
        if !outcome.removed.isEmpty {
            // Path-only records survive any verified re-import. Old pinned
            // references survive only if that very file was re-imported.
            let expected = movingIPAStamps.mapValues { $0.original }
            let readded = outcome.removed.filter { movingIPAStamps[$0]?.keepsImport(at: outcome.present[$0]) == true }
            let retired = outcome.removed.subtracting(readded)
            let restored = readded.filter { expected[$0]?.matchesIPA(outcome.present[$0]) == true }
            let removed = outcome.removed.subtracting(restored)
            func moved(_ url: URL, _ stamp: Core.FileStamp?) -> Bool {
                let path = url.standardizedFileURL.path
                return removed.contains(path) && expected[path]?.matchesIPA(stamp) == true
            }
            manuallyAddedIPAs.removeAll { retired.contains($0.standardizedFileURL.path) }
            let gone = Set(selectedIPAs.files.filter { moved($0, selectedIPAs.stamps[$0]) })
            if !gone.isEmpty { selectedIPAs.remove(gone) }
            recentIPAOutputs.removeAll { retired.contains($0.standardizedFileURL.path) }
            for (id, entry) in setupSelections where !entry.ipaPath.isEmpty {
                guard moved(URL(fileURLWithPath: entry.ipaPath), entry.stamp) else { continue }
                setupSelections[id]?.ipaPath = ""
                setupSelections[id]?.stamp = nil
            }
            if let item = deviceSelection, moved(item.url, item.stamp) { deviceSelection = nil }
            if let batch = deviceLibrary.batch {
                let stale = Set(batch.files.filter { moved($0, batch.stamps[$0]) })
                if !stale.isEmpty {
                    deviceLibrary.batch?.remove(stale)
                    if deviceLibrary.batch?.files.isEmpty == true { deviceLibrary.batch = nil }
                }
            }
            for path in removed {
                let url = URL(fileURLWithPath: path).standardizedFileURL
                if moved(url, ipaStatuses[url]?.stamp) { ipaStatuses[url] = nil }
                if moved(url, deviceObservedFiles[url]?.stamp) { deviceObservedFiles[url] = nil }
            }
            for (directory, result) in folderListings {
                if case .success(let files) = result, files.contains(where: { retired.contains($0.path) }) {
                    folderListings[directory] = .success(files.filter { !retired.contains($0.path) })
                }
            }
            store.removeTrashedDownloads(removed, expected: expected)
        }
        refreshIPAReferences()
        ipaFolderRevision += 1
        if failures.isEmpty {
            showCompletion("已将 \(outcome.removed.count) 份 IPA 移到废纸篓")
        } else {
            completionNotice = nil
            taskAlertText = Core.trashFailureMessage(moved: outcome.removed.count, failures: failures)
        }
    }

    func refreshIPAReferences(periodic: Bool = false) {
        let setupFiles = setupSelections.values.compactMap { item in
            item.ipaPath.isEmpty ? nil : URL(fileURLWithPath: item.ipaPath)
        }
        let deviceFiles = deviceSelection.map { [$0.url] } ?? []
        let trash = trashRequest
        let paths = downloadedIPAs.map(\.url) + manuallyAddedIPAs + recentIPAOutputs + inputIPAs + setupFiles + deviceFiles
        let preview = trash?.items.map(\.url) ?? []
        let selection = selectedIPAs
        let setup = setupSelections
        let pinnedDevice = deviceSelection
        let outputs = Set(recentIPAOutputs)
        references.refresh(Set((paths + preview).map(\.standardizedFileURL)), downloads: downloadedIPAs, periodic: periodic) { facts, changes in
            if !changes.isEmpty && store.canEditDownloads {
                let removed = downloadedIPAs.filter { changes.removed.contains($0.identity) }
                if store.updateDownloads(changes.apply), !removed.isEmpty {
                    for entry in removed { ipaStatuses[entry.url.standardizedFileURL] = nil }
                    ipaFolderRevision += 1
                }
            }
            if let trash { validateTrash(trash, facts: facts) }
            // Still discard stale selections after dismissal. Suppress only a
            // late notice for the dismissed preview, never an unrelated change.
            let dismissed = trashRequest?.id != trash?.id
            func shouldNotify(_ file: URL, _ pin: Core.FileStamp?) -> Bool {
                guard let trash, dismissed else { return true }
                return trash.expected[file.path]?.matchesIPA(pin) != true
            }
            if selection == selectedIPAs, selectedIPAs.discardChanged(facts),
               selection.files.contains(where: { selectedIPAs.stamps[$0] == nil && shouldNotify($0, selection.stamps[$0]) }) {
                selectionChangedNotice()
            }
            if let pinnedDevice, deviceSelection == pinnedDevice {
                let url = pinnedDevice.url.standardizedFileURL
                if let fact = facts[url], !pinnedDevice.stamp.matchesIPA(fact.stamp) {
                    deviceSelection = nil
                    if page == .device && shouldNotify(url, pinnedDevice.stamp) { selectionChangedNotice() }
                }
            }
            for (id, item) in setup where !item.ipaPath.isEmpty {
                guard setupSelections[id]?.ipaPath == item.ipaPath, setupSelections[id]?.stamp == item.stamp else { continue }
                let url = URL(fileURLWithPath: item.ipaPath).standardizedFileURL
                if let fact = facts[url], item.stamp?.matchesIPA(fact.stamp) != true {
                    setupSelections[id]?.ipaPath = ""
                    setupSelections[id]?.stamp = nil
                    if store.selected == id && shouldNotify(url, item.stamp) { selectionChangedNotice() }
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
    func exportDiagnostic(_ report: String) {
        let panel = NSSavePanel()
        panel.title = "导出诊断"
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "UnfairPlay-diagnostic.txt"
        panel.directoryURL = defaultDownloadFolder
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            let target = try Core.OutputTarget(destination)
            try Core.exportDiagnosticData(Data(report.utf8), to: target)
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
        taskAlertText = Core.operationError(title: title, hint: runner.hint, output: runner.output)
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
        guard !account.isDeletingInProgress || revoke else { alertText = "此档案的删除尚未完成，请继续删除。"; done?(false); return }
        let prefix = ["--profile", id.uuidString, "--format", "json"]
        var arguments = args
        let login = args.starts(with: ["auth", "login"])
        if login { arguments.append("--desk-confirm-login") }
        if login, let email = account.appleID ?? account.requestedAppleID {
            if let index = arguments.firstIndex(of: "--email"), index + 1 < arguments.count { arguments[index + 1] = email }
            else { arguments += ["--email", email] }
        }
        if (arguments.first == "download" || arguments.first == "get-version-metadata"), let email = account.appleID { arguments += ["--expected-account", email] }
        if revoke { SessionKeyChannel.forget(id) }
        let bindLogin = login ? store.loginBinding(id) : nil
        runner.launch(tool("ipatool"), prefix + arguments, title: title, holdsCompletion: holdsCompletion,
                      sessionAccount: id, deletingSession: revoke, privateNames: [account.name], bindLogin: bindLogin) { ok in
            if let reason = runner.loginBindingError {
                runner.markDiagnosticFailure("账户身份校验未通过", detail: reason)
                taskAlertText = reason; runner.title = "账户身份校验未通过"; done?(false); return
            }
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
                    if !login, try store.bindRefreshedSession(id, refresh: runner.sessionRefresh ?? Core.refreshedSession(in: runner.output)) {
                        if !needsLogin { noteVerified(id) }
                        if store.selected == id { syncAccountRegion() }
                    }
                } catch {
                    runner.markDiagnosticFailure("账户身份校验未通过", detail: error.localizedDescription)
                    taskAlertText = error.localizedDescription; runner.title = "账户身份校验未通过"; done?(false); return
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
                    guard let email = runner.confirmedLogin, email == Core.email(in: runner.output) else {
                        throw DeskError("未能验证登录账户身份，请查看输出后重试。")
                    }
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
                    taskAlertText = error.localizedDescription; runner.title = "账户身份校验未通过"; done?(false); return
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
                    taskAlertText = error.localizedDescription; runner.title = "账户身份校验未通过"; done?(false); return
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
                taskAlertText = "登录凭据已清除，但 Cookie 清理失败：\(error.localizedDescription)"
            }
        }
    }
    func deleteModel(_ account: Profile) {
        guard !store.organizingReports else { noticeText = "正在核对旧报告归属，请稍后重试。"; return }
        guard !runner.busy, store.profiles.contains(where: { $0.id == account.id && !$0.isDeletingInProgress }) else { return }
        let directory = store.root.appendingPathComponent("Models/\(account.id.uuidString)")
        Task { @MainActor in
            let outcome = await runner.fileWork("正在删除模型…") { try Core.recycleModels(in: directory) }
            store.refreshModel(force: true)
            store.refreshLegacyCount()
            switch outcome {
            case .success(let removed):
                noticeText = removed ? "“\(account.name)”的模型已移到废纸篓。登录信息仍然保留，可重新初始化或导入模型。" : "当前账户没有可删除的模型。"
            case .failure(let error): taskAlertText = "删除模型失败：\(error.localizedDescription)"
            }
        }
    }
    func deleteAccount(_ account: Profile) {
        guard !store.organizingReports else { noticeText = "正在核对旧报告归属，请稍后重试。"; return }
        guard !runner.busy, store.storageReady, store.selected == account.id else { return }
        let alreadyRevoked = store.profiles.first(where: { $0.id == account.id })?.isPostRevocationDeleting == true
        let blockedMessage = alreadyRevoked ? "继续删除前检查未通过。\n" : "删除前检查未通过，本次未清除登录信息。\n"
        do {
            try store.preflightWrite()
        } catch {
            taskAlertText = blockedMessage + error.localizedDescription
            return
        }
        let root = store.root
        Task { @MainActor in
            guard !runner.busy, store.selected == account.id else { return }
            do {
                try store.preflightWrite()
                let preflight = try await runner.fileWork("正在核对待删除档案的关联数据与临时任务…") {
                    try Core.preflightAccountDeletion(account.id, root: root)
                }.get()
                guard !runner.busy, store.selected == account.id else { return }
                if let warning = preflight.warning {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "仍要删除“\(account.name)”的档案吗？"
                    var guidance: [String] = [warning]
                    if !preflight.jobs.damaged.isEmpty {
                        guidance.append("可先从账户菜单的「处理遗留临时任务」定位异常任务登记。")
                    }
                    if !preflight.reports.damaged.isEmpty {
                        guidance.append("损坏的旧报告将保留在共享 Reports 目录，不会随本次删除移除。")
                    }
                    alert.informativeText = guidance.joined(separator: "\n")
                    alert.addButton(withTitle: "取消")
                    alert.addButton(withTitle: "保留异常文件并继续删除")
                    guard alert.runModal() == .alertSecondButtonReturn else { return }
                }
                try store.preflightWrite()
                if !alreadyRevoked {
                    try store.beginRevokingDeletion(account.id)
                }
                finishDeletingAccount(account,
                                      alreadyRevoked: alreadyRevoked,
                                      retainedJobs: preflight.jobs.damaged.count,
                                      retainedReports: preflight.reports.damaged.count)
            } catch {
                taskAlertText = blockedMessage + error.localizedDescription
            }
        }
    }
    @MainActor
    private func performPostRevocationAccountCleanup(_ account: Profile, retainedJobs: Int, retainedReports: Int) async {
        do {
            SessionKeyChannel.forget(account.id)
            try store.markDeleting(account.id)
            let root = store.root
            try await runner.fileWork("正在清理账户数据…") { try Core.removeAccountData(account.id, root: root) }.get()
            try store.remove(account)
            store.refreshLegacyCount()
            store.updateDownloads { rows in
                for index in rows.indices where rows[index].accountID == account.id {
                    rows[index].accountID = nil
                }
            }
            accountToLogin = nil
            clearLoginAccount = nil
            catalog.clearPurchaseStatus(for: account.id)
            accountsNeedingLogin.remove(account.id)
            verifiedAccounts[account.id] = nil
            setupSelections.removeValue(forKey: account.id)
            runner.log = ""; runner.currentLine = ""; runner.output = ""; operationAccount = ""
            runner.title = "“\(account.name)”账户档案已删除"
            var suffix = ""
            if retainedJobs > 0 {
                suffix += "\n已保留 \(retainedJobs) 条无法确认归属的临时任务登记及对应文件。"
            }
            if retainedReports > 0 {
                suffix += "\n已保留 \(retainedReports) 份损坏或无法确认归属的旧报告原件。"
            }
            noticeText = "“\(account.name)”的账户档案、登录信息、会话目录、模型目录和关联报告已彻底删除。" + suffix
        } catch {
            runner.markDiagnosticFailure("清理账户数据失败", detail: error.localizedDescription)
            store.objectWillChange.send()
            taskAlertText = "该账户的登录凭据已清除，但档案删除未完成：\(error.localizedDescription)\n解除目录或文件限制后，可从账户菜单继续完成删除。"
        }
    }
    private func finishDeletingAccount(_ account: Profile, alreadyRevoked: Bool, retainedJobs: Int, retainedReports: Int) {
        guard !runner.busy, store.selected == account.id else { return }
        if alreadyRevoked {
            Task { @MainActor in
                await performPostRevocationAccountCleanup(account, retainedJobs: retainedJobs, retainedReports: retainedReports)
            }
            return
        }
        run("ipatool", ["auth", "revoke"], "正在删除“\(account.name)”账户档案", accountID: account.id, holdsCompletion: true) { ok in
            Task { @MainActor in
                defer { runner.finishCompletion() }
                guard ok else {
                    try? store.cancelRevokingDeletion(account.id)
                    return
                }
                await performPostRevocationAccountCleanup(account, retainedJobs: retainedJobs, retainedReports: retainedReports)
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
        guard !store.organizingReports else { noticeText = "正在核对旧报告归属，请稍后重试。"; return }
        guard !runner.busy else { return }
        guard let dest = store.profileURL, store.canUseSelected, let accountID = store.selected else { noticeText = "请先选择可用账户。"; return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let root = store.root
        Task { @MainActor in
            guard store.selected == accountID, let writer = store.jobWriter else { return }
            let prepared = await runner.fileWork("正在准备导入模型…") {
                let stage = try WorkStage.create(beside: root.appendingPathComponent("import.ipa"), writer: writer, accountID: accountID)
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
            case .failure(let error): taskAlertText = error.localizedDescription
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
                                taskAlertText = alertText.map { $0 + "\n\n" + message } ?? message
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
                        case .failure(let error): taskAlertText = error.localizedDescription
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
            let stage = try WorkStage.create(beside: destination.url, writer: store.jobWriter, accountID: accountID)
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
                            taskAlertText = alertText.map { $0 + "\n\n" + message } ?? message
                        }
                        runner.finishCompletion()
                    }
                    guard ok else { return }
                    runner.recordStage("正在读取 IPA 信息")
                    let scanned = await IPAStatusScanner.read([stage.ipa], cached: [:])[stage.ipa]
                    let metadata = scanned?.metadata
                    let actualVersion = DownloadedIPA.versionForFilename(metadata?.version, versionID: "") ?? suggestedVersion
                    let name = direct ? DownloadedIPA.filename(for: appName, noUpdate: noUpdate, version: actualVersion) : nil
                    let producedStamp = try? Core.fileStamp(stage.ipa)
                    guard let publication = await publishCompletedIPA(stage.ipa, destination: destination,
                                                                      forbidding: [stage.directory],
                                                                      suggestedName: name,
                                                                      expectedSource: producedStamp) else {
                        stage.markReadyForCleanup()
                        return
                    }
                    stage.markReadyForCleanup()
                    let saved = publication.url
                    let file = saved.standardizedFileURL
                    guard let stamp = publication.verifiedStamp() else {
                        ipaStatuses[file] = nil
                        ipaFolderRevision += 1
                        refreshIPAReferences()
                        let message = "保存后目标文件发生变化或无法核对，未将当前位置的文件登记为本次下载。请在 Finder 中检查。"
                        runner.markDiagnosticFailure("保存结果核对失败", detail: message)
                        taskAlertText = message
                        return
                    }
                    if paid { catalog.recordPurchaseStatus(.owned, for: id, accountID: accountID) }
                    let entry = await Task.detached(priority: .userInitiated) {
                        DownloadedIPA(url: saved, appName: appName, accountID: accountID, appID: id,
                                      version: actualVersion, bundleID: metadata?.bundleID ?? app?.bundleID, stamp: stamp)
                    }.value
                    let recorded = store.updateDownloads { rows in
                        rows.removeAll { $0.id == entry.id }
                        rows.insert(entry, at: 0)
                    }
                    if !recorded && store.downloadHistory.unreadable {
                        noticeText = "IPA 已保存，但旧下载记录无法读取。可在「已下载 IPA」中备份并重建列表。"
                    }
                    refreshIPAReferences()
                    ipaStatuses[file] = scanned?.saved(at: file, stamp: stamp)
                    ipaFolderRevision += 1
                    savedFile = saved
                }
            }
        } catch { alertText = error.localizedDescription }
    }
    func showSelectedIPAReport() {
        guard inputIPAs.count == 1, let file = inputIPAs.first,
              let stamp = selectedIPAs.stamps[file] else { return }
        showIPAReport(file, expected: stamp)
    }

    func showIPAReport(_ file: URL, expected: Core.FileStamp) {
        guard page == .decrypt, !runner.canReply, selectedReport == nil, trashRequest == nil else { return }
        let root = store.root
        let lookup = Task.detached(priority: .userInitiated) {
            try IPASavedReport.find(for: file, root: root, expected: expected)
        }
        let request = fileActions.begin(.report, onCancel: { lookup.cancel() })
        Task { @MainActor in
            let result = await lookup.result
            guard fileActions.finish(request), page == .decrypt, !runner.canReply,
                  selectedReport == nil, trashRequest == nil else { return }
            guard expected.matchesIPA(IPAFileFact.read(file).stamp),
                  selectedIPAs.stamps[file]?.matchesIPA(expected) != false else {
                ipaFolderRevision += 1
                refreshIPAReferences()
                selectionChangedNotice()
                return
            }
            switch result {
            case .success(let report): selectedReport = report
            case .failure(let error): noticeText = error.localizedDescription
            }
        }
    }
    func retryPendingAccountReports(_ accountID: UUID) {
        guard !runner.busy, store.storageReady else { return }
        let root = store.root
        Task { @MainActor in
            let outcome = await runner.fileWork("正在重试归档解密报告…") {
                try Core.retryPendingReports(for: accountID, root: root)
            }
            store.refreshPendingReportsCount()
            switch outcome {
            case .success(let (archived, _)):
                showCompletion("已归档 \(archived.count) 份解密报告")
            case .failure(let error):
                taskAlertText = "归档解密报告仍未完成：\(error.localizedDescription)"
            }
        }
    }

    private func discardPendingAccountReports(_ accountID: UUID) {
        guard !runner.busy, store.storageReady else { return }
        let review = Core.reviewPendingReports(for: accountID, root: store.root)
        let confirmedIDs = Set(review.records.map(\.id))
        let count = confirmedIDs.count
        guard count > 0 else {
            store.refreshPendingReportsCount()
            return
        }
        var highlights = [
            "仅移除当前已确认的 \(count) 份有效待归档记录",
            "已导出的解密 IPA 完整保留，不再自动关联对应的本地解密报告"
        ]
        if !review.damaged.isEmpty {
            highlights.append("目录中另有 \(review.damaged.count) 份异常或无法读取的文件将原样保留供手动核对")
        }
        confirmationPrompt = DeskConfirmationPrompt(
            symbol: "trash",
            title: "放弃 \(count) 份待归档解密报告？",
            subtitle: store.profiles.first(where: { $0.id == accountID })?.name,
            message: "放弃后将移除本次确认的 \(count) 份待归档报告记录；磁盘上已保存的解密后 IPA 文件及任何未确认或异常文件均不受影响。",
            highlights: highlights,
            confirmTitle: "放弃 \(count) 份记录",
            destructive: true,
            action: {
                let root = store.root
                Task { @MainActor in
                    let outcome = await runner.fileWork("正在清理待归档报告…") {
                        try Core.discardPendingReports(for: accountID, matching: confirmedIDs, root: root)
                    }
                    store.refreshPendingReportsCount()
                    switch outcome {
                    case .success:
                        showCompletion("已放弃 \(count) 份待归档报告", duration: 3)
                    case .failure(let error):
                        taskAlertText = error.localizedDescription
                    }
                }
            }
        )
    }

    @MainActor func saveCompletedIPA(_ temporary: URL, destination: Core.OutputTarget,
                                     protecting input: URL? = nil, forbidding forbidden: [URL] = [],
                                     expectedSource: Core.FileStamp? = nil) async -> URL? {
        await publishCompletedIPA(temporary, destination: destination, protecting: input,
                                  forbidding: forbidden, expectedSource: expectedSource)?.url
    }
    @MainActor func promptBatchSaveRecovery(_ remaining: [Core.DeferredBatchSaveItem]) -> Core.BatchSaveRecoveryDecision {
        let alert = NSAlert()
        alert.messageText = remaining.count == 1 ? "有 1 份已完成的结果未能保存" : "有 \(remaining.count) 份已完成的结果未能保存"
        let lines = remaining.prefix(4).map { "\($0.input.lastPathComponent)：\($0.lastError)" }.joined(separator: "\n")
        let more = remaining.count > 4 ? "\n另有 \(remaining.count - 4) 份结果待保存。" : ""
        alert.informativeText = "原位置已有文件未被覆盖。可选择其他文件夹保存这些已完成的结果，无需重新处理。\n\n\(lines)\(more)"
        alert.addButton(withTitle: "选择其他文件夹…")
        alert.addButton(withTitle: "重试原位置")
        alert.addButton(withTitle: "放弃未保存结果")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let picker = NSOpenPanel()
            picker.canChooseDirectories = true
            picker.canChooseFiles = false
            picker.canCreateDirectories = true
            picker.directoryURL = remaining.first?.failedTarget.url.deletingLastPathComponent() ?? defaultDownloadFolder
            picker.message = "选择用于保存未完成写入结果的文件夹。"
            picker.prompt = "保存到此文件夹"
            return .chooseDirectory(picker.runModal() == .OK ? picker.url : nil)
        case .alertSecondButtonReturn:
            return .retryOriginal
        case .alertThirdButtonReturn:
            return .abandon
        default:
            return .chooseDirectory(nil)
        }
    }
    @MainActor func presentInvalidSaveLocation(_ failure: Error) {
        let warning = NSAlert()
        warning.alertStyle = .warning
        warning.messageText = "无法使用所选保存位置"
        warning.informativeText = failure.localizedDescription
        warning.addButton(withTitle: "好")
        warning.runModal()
    }
    @MainActor func publishCompletedIPA(_ temporary: URL, destination: Core.OutputTarget,
                                        protecting input: URL? = nil, forbidding forbidden: [URL] = [],
                                        suggestedName: String? = nil,
                                        expectedSource: Core.FileStamp? = nil) async -> Core.Publication? {
        var destination = destination
        var preferred = suggestedName
        runner.protectDiagnosticFile(destination.url)
        let pinnedSource = expectedSource ?? (try? Core.fileStamp(temporary))
        while true {
            let chosen = destination, name = preferred
            preferred = nil
            let attempted = await Task.detached(priority: .userInitiated) {
                DownloadedIPA.finalTarget(initial: chosen, suggestedName: name)
            }.value
            let outcome = await runner.savePublication(to: attempted.url) {
                try attempted.publishFile(temporary, protecting: input, forbidding: forbidden, expectedSource: pinnedSource)
            }
            switch outcome {
            case .success(let publication): return publication
            case .failure(let error):
                let next = attempted.recover(protecting: input, forbidding: forbidden, decide: {
                    let alert = NSAlert()
                    alert.messageText = "结果已完成，但未能保存"
                    alert.informativeText = "\(error.localizedDescription)\n可选择其他位置，无需重新处理。\n\(attempted.url.path)"
                    alert.addButton(withTitle: "另存为…")
                    alert.addButton(withTitle: "重试原位置")
                    alert.addButton(withTitle: "放弃结果")
                    switch alert.runModal() {
                    case .alertFirstButtonReturn:
                        let panel = NSSavePanel()
                        panel.directoryURL = attempted.url.deletingLastPathComponent()
                        panel.nameFieldStringValue = attempted.url.lastPathComponent
                        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
                        return .choose(panel.runModal() == .OK ? panel.url : nil)
                    case .alertSecondButtonReturn: return .retry
                    case .alertThirdButtonReturn: return .abandon
                    default: return .choose(nil)
                    }
                }, invalid: { failure in
                    presentInvalidSaveLocation(failure)
                })
                guard let next else {
                    runner.abandonSave()
                    return nil
                }
                destination = next
            }
        }
    }
    func setup() {
        guard !store.organizingReports else { noticeText = "正在核对旧报告归属，请稍后重试。"; return }
        guard !runner.busy, store.canUseSelected, let model = store.profileURL, let accountID = store.selected else { return }
        refreshIPAReferences()
        guard pendingSetupIPA == nil, !appPath.isEmpty, !setupIPA.isEmpty else { return }
        let app = appPath
        let source = URL(fileURLWithPath: setupIPA)
        guard let expected = setupSelections[accountID]?.stamp else { selectionChangedNotice(); return }
        let root = store.root
        Task { @MainActor in
            guard store.selected == accountID, let writer = store.jobWriter else { return }
            let prepared = await runner.fileWork("正在准备初始化 IPA…") {
                try Core.reviewLegacyReports(for: [], root: root)
                try Core.privateDirectory(model)
                guard FileManager.default.fileExists(atPath: app) else { throw DeskError("所选应用已不存在，请重新选择。") }
                let input = source.resolvingSymlinksInPath()
                guard expected.matchesIPA(IPAFileFact.readable(source).stamp), expected.matchesIPA(try Core.fileStamp(input)) else {
                    throw DeskError("选择的 IPA 已变化或不可读，请重新选择。")
                }
                // The main app can read the chosen file under its own macOS privacy permissions.
                // The privileged helper opens only the private copy, outside Downloads/Desktop.
                let stage = try WorkStage.create(beside: root.appendingPathComponent("setup.ipa"), writer: writer, accountID: accountID)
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
                    taskAlertText = "UnfairPlay 无法读取所选 IPA。请重新选取文件，或在「系统设置 → 隐私与安全性 → 文件与文件夹」允许 UnfairPlay 访问它所在的文件夹。\n\n\(error.localizedDescription)"
                } else {
                    taskAlertText = "无法准备初始化 IPA：\(error.localizedDescription)"
                }
            case .success(let stage):
                run("authorize", ["setup", "--app", app, "--ipa", stage.ipa.path, "--model-dir", model.path], "等待系统授权并初始化", privileged: true) { ok in
                    do { try stage.cleanup() } catch {
                        let message = "临时 IPA 清理失败：\(error.localizedDescription)"
                        runner.markDiagnosticFailure("临时 IPA 清理失败", detail: message)
                        taskAlertText = alertText.map { $0 + "\n\n" + message } ?? message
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
    @ViewState private var showOriginal = false

    var body: some View {
        VStack(spacing: 14) {
            DeskSheetHeader(symbol: "exclamationmark.triangle", title: "操作提示",
                            message: showOriginal ? "原文可能含个人信息，请勿截图转发。复制和导出仍使用脱敏内容。"
                                                  : "已隐藏敏感信息。分享前请再次核对内容。")
            if detail != safeDetail {
                Button(showOriginal ? "返回脱敏详情" : "查看原始错误") { showOriginal.toggle() }
                    .buttonStyle(.link)
            }
            ScrollView {
                Group {
                    if showOriginal {
                        Text(detail).textSelection(.disabled)
                    } else {
                        Text(safeDetail).textSelection(.enabled)
                    }
                }
                    .font(.system(size: 12))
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

@MainActor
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
