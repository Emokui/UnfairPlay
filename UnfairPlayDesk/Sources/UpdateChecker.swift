import Foundation
import Combine

@MainActor final class UpdateChecker: ObservableObject {
    typealias DataFetcher = (URLRequest) async throws -> (Data, URLResponse)

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }
    static let releaseURL = URL(string: "https://github.com/Emokui/UnfairPlay/releases/latest")!
    @Published private(set) var available: String?
    @Published private(set) var confirmedCurrent = false
    var statusText: String {
        message ?? (confirmedCurrent ? "当前已是最新版本。" : "尚未完成正式版本检查。")
    }
    @Published private(set) var checking = false
    @Published private(set) var message: String?
    private var checkedAutomatically = false
    private let fetch: DataFetcher
    private let versionProvider: () -> String

    init(
        fetch: @escaping DataFetcher = { try await URLSession.shared.data(for: $0) },
        versionProvider: @escaping () -> String = { UpdateChecker.currentVersion }
    ) {
        self.fetch = fetch
        self.versionProvider = versionProvider
    }

    func check(manual: Bool = false) async {
        guard !checking, manual || !checkedAutomatically else { return }
        checkedAutomatically = true
        checking = true
        confirmedCurrent = false
        message = nil
        defer { checking = false }
        let localVersion = versionProvider()
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/Emokui/UnfairPlay/releases/latest")!)
            request.timeoutInterval = 15
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("UnfairPlay/\(localVersion)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await fetch(request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else {
                throw DeskError("暂时无法获取更新，请稍后重试。")
            }
            switch http.statusCode {
            case 200:
                break
            case 404:
                available = nil
                message = "当前尚无已发布的正式版本。"
                return
            case 403, 429:
                throw DeskError("GitHub 更新接口请求受限，请稍后重试。")
            default:
                throw DeskError("暂时无法获取更新（HTTP \(http.statusCode)），请稍后重试。")
            }
            struct Release: Decodable {
                let tag: String
                let draft: Bool
                let prerelease: Bool
                enum CodingKeys: String, CodingKey { case tag = "tag_name", draft, prerelease }
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            guard !release.draft, !release.prerelease else {
                available = nil
                return
            }
            guard Self.parse(release.tag) != nil, Self.parse(localVersion) != nil else {
                throw DeskError("无法识别版本号，请稍后重试。")
            }
            available = Self.isNewer(release.tag, than: localVersion) ? release.tag : nil
            confirmedCurrent = available == nil
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                message = "检查更新已取消，请重试。"
                return
            }
            if let deskError = error as? DeskError {
                message = deskError.localizedDescription
            } else if error is DecodingError {
                message = "更新信息格式异常，请稍后重试。"
            } else {
                message = "检查更新失败，请检查网络后重试。"
            }
        }
    }

    private static func parse(_ version: String) -> (numbers: [Int], prerelease: Bool)? {
        var text = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let build = text.split(separator: "+", omittingEmptySubsequences: false)
        guard build.count <= 2, build.allSatisfy({ !$0.isEmpty }), let core = build.first else { return nil }
        let parts = core.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty }), let base = parts.first else { return nil }
        let components = base.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = components.compactMap { Int($0) }
        guard components.count == 3, numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        return (numbers, parts.count == 2)
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let remote = parse(candidate), let local = parse(current) else { return false }
        if remote.numbers != local.numbers { return local.numbers.lexicographicallyPrecedes(remote.numbers) }
        return local.prerelease && !remote.prerelease
    }
}
