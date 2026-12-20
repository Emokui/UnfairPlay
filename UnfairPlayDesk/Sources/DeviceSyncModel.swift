import Foundation

enum DeviceAirFairState: Equatable {
    case syncedOnDevice
    case unsyncedPreviouslySynced
    case unsynced
    case unknown(previouslySynced: Bool)

    var isConfirmedSynced: Bool {
        self == .syncedOnDevice
    }

    var badgeTitle: String {
        switch self {
        case .syncedOnDevice:
            return "已同步 AirFair"
        case .unsyncedPreviouslySynced:
            return "曾同步 · 未检测到标记"
        case .unsynced:
            return "已信任 · 待同步"
        case .unknown(let previouslySynced):
            return previouslySynced ? "状态待确认（曾同步）" : "状态待确认"
        }
    }
}

struct ConnectedIOSDevice: Decodable, Identifiable, Equatable {
    let udid: String
    let name: String
    let productType: String
    let productVersion: String
    let buildVersion: String?
    let connection: String
    let paired: Bool
    var airfairSynced: Bool
    var airfairStatus: String?
    let statusHint: String?

    var id: String { udid }

    enum CodingKeys: String, CodingKey {
        case udid, name, connection, paired
        case productType = "product_type"
        case productVersion = "product_version"
        case buildVersion = "build_version"
        case airfairSynced = "airfair_synced"
        case airfairStatus = "airfair_status"
        case statusHint = "status_hint"
    }

    func resolvedAirFairState(locallyRecorded: Bool) -> DeviceAirFairState {
        if airfairSynced || airfairStatus == "synced" {
            return .syncedOnDevice
        }
        if airfairStatus == "unsynced" {
            return locallyRecorded ? .unsyncedPreviouslySynced : .unsynced
        }
        return .unknown(previouslySynced: locallyRecorded)
    }

    var systemSummary: String {
        let parts = [
            productType.isEmpty ? nil : productType,
            productVersion.isEmpty ? nil : "iOS \(productVersion)",
            connection.isEmpty ? nil : connection
        ].compactMap { $0 }
        return parts.joined(separator: " · ")
    }
}

struct DeviceSelectionTracker: Equatable {
    private(set) var selectedUDID: String?
    private(set) var pinnedUDID: String?
    private(set) var pinnedName: String?
    private(set) var disconnectedDeviceName: String?

    static func canonicalUDID(_ udid: String) -> String {
        udid.replacingOccurrences(of: "-", with: "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    mutating func select(_ udid: String, in devices: [ConnectedIOSDevice]) {
        let key = Self.canonicalUDID(udid)
        guard !key.isEmpty else { return }
        if let match = devices.first(where: { Self.canonicalUDID($0.udid) == key }) {
            selectedUDID = match.udid
            pinnedUDID = key
            pinnedName = match.name
            disconnectedDeviceName = nil
        } else {
            selectedUDID = nil
            pinnedUDID = key
        }
    }

    mutating func applyRefresh(_ devices: [ConnectedIOSDevice]) {
        if let pinned = pinnedUDID {
            if let match = devices.first(where: { Self.canonicalUDID($0.udid) == pinned }) {
                selectedUDID = match.udid
                pinnedName = match.name
                disconnectedDeviceName = nil
            } else {
                selectedUDID = nil
                disconnectedDeviceName = pinnedName ?? "原选设备"
            }
            return
        }
        if let initial = devices.first(where: { $0.connection.contains("USB") }) ?? devices.first {
            selectedUDID = initial.udid
            pinnedUDID = Self.canonicalUDID(initial.udid)
            pinnedName = initial.name
            disconnectedDeviceName = nil
        } else {
            selectedUDID = nil
            disconnectedDeviceName = nil
        }
    }

    mutating func clearOnError() {
        selectedUDID = nil
    }

    func activeDevice(in devices: [ConnectedIOSDevice]) -> ConnectedIOSDevice? {
        guard let selectedUDID else { return nil }
        let key = Self.canonicalUDID(selectedUDID)
        return devices.first { Self.canonicalUDID($0.udid) == key }
    }
}

struct DeviceListResponse: Decodable {
    let success: Bool
    let devices: [ConnectedIOSDevice]?
    let error: String?
}

struct DeviceIPASelection: Equatable {
    var url: URL
    var stamp: Core.FileStamp
}

enum C1F2Naming {
    static func suggestedFilename(for input: URL) -> String {
        let stem = input.deletingPathExtension().lastPathComponent
        if stem.lowercased().hasSuffix(".c1f2") {
            return stem + ".ipa"
        }
        return stem + ".c1f2.ipa"
    }

    static func unusedTarget(for input: URL, in folder: URL) throws -> Core.OutputTarget {
        var stem = input.deletingPathExtension().lastPathComponent
        if stem.lowercased().hasSuffix(".c1f2") {
            stem = String(stem.dropLast(5))
        }
        var index = 1
        while true {
            let suffix = index == 1 ? "" : "-\(index)"
            let target = try Core.OutputTarget(folder.appendingPathComponent("\(stem)\(suffix).c1f2.ipa"))
            if target.original == nil { return target }
            index += 1
        }
    }
}
