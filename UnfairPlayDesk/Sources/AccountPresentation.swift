import SwiftUI

extension ContentView {
    func requiresLogin(_ id: UUID) -> Bool {
        accountsNeedingLogin.contains(id) || sessionStates[id]?.needsLogin == true
    }
    var needsSelectedLogin: Bool { store.selected.map(requiresLogin) ?? false }

    private var hasBoundAccount: Bool {
        store.canUseSelected && store.selectedProfile?.appleID != nil && store.selectedProfile?.loginCleared != true
    }
    var sessionCheckPending: Bool {
        hasBoundAccount && !needsSelectedLogin && store.selected.flatMap { sessionStates[$0] } == nil
    }
    var sessionCheckFailed: Bool {
        hasBoundAccount && !needsSelectedLogin && store.selected.flatMap { sessionStates[$0] } == .inaccessible
    }
    var canDownload: Bool {
        hasBoundAccount && !needsSelectedLogin && store.selected.flatMap { sessionStates[$0] }?.usable == true
    }

    func accountStatus(_ profile: Profile) -> String {
        if profile.deletionPending == true { return "待完成删除" }
        if profile.loginCleared == true { return "登录已清除" }
        if profile.appleID == nil { return "未登录" }
        if accountsNeedingLogin.contains(profile.id) { return "需要重新登录" }
        guard let state = sessionStates[profile.id] else { return "正在核对会话" }
        if state == .saved && verifiedAccounts[profile.id] != nil { return "本次已验证" }
        return state.rawValue
    }

    func shortAccountStatus(_ profile: Profile) -> String {
        switch accountStatus(profile) {
        case Core.SessionAvailability.saved.rawValue: return "会话已保存"
        case Core.SessionAvailability.legacy.rawValue: return "待迁移"
        case Core.SessionAvailability.inaccessible.rawValue: return "读取失败"
        case Core.SessionAvailability.missing.rawValue, Core.SessionAvailability.invalid.rawValue: return "需重新登录"
        default: return accountStatus(profile)
        }
    }

    func noteVerified(_ id: UUID) {
        sessionRefresh = UUID()
        accountsNeedingLogin.remove(id)
        verifiedAccounts[id] = Core.sessionStamp(accountID: id, root: store.root)
        sessionStates[id] = verifiedAccounts[id] == nil ? nil : .saved
        if sessionStates[id] == nil { refreshSessions() }
    }

    func showLocalSessionStatus() { refreshSessions(showNotice: true) }

    func refreshSessions(showNotice: Bool = false) {
        guard store.storageReady else { return }
        let token = UUID()
        sessionRefresh = token
        let root = store.root
        let selected = store.selected
        let ids = store.profiles.filter {
            $0.appleID != nil && $0.loginCleared != true && $0.deletionPending != true
        }.map(\.id)
        Task { @MainActor in
            let verified = verifiedAccounts
            let (states, retained) = await Task.detached(priority: .utility) {
                let states = Dictionary(uniqueKeysWithValues: ids.map { ($0, Core.sessionAvailability(accountID: $0, root: root)) })
                let retained = verified.filter { id, stamp in
                    states[id] == .saved && Core.sessionStamp(accountID: id, root: root) == stamp
                }
                return (states, retained)
            }.value
            guard sessionRefresh == token else { return }
            sessionStates = states
            verifiedAccounts = verifiedAccounts.filter { retained[$0.key] == $0.value }
            if showNotice, store.selected == selected, let profile = store.selectedProfile {
                showCompletion(accountStatus(profile), detail: profile.name, duration: 4, symbol: "info.circle")
            }
        }
    }
}
