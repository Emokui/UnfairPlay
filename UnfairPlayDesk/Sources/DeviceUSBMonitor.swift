import Combine
import Darwin
import Foundation
import IOKit
import IOKit.usb
import os

// Listens on /var/run/usbmuxd for Attached, Detached and Paired notifications.
// Covers Wi-Fi device discovery, post-handshake USB readiness and "Trust This Computer" pairing.
final class USBMuxEventStream: Sendable {
    private struct State: Sendable {
        var fd: Int32 = -1
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let socketPath: String
    private let openRawSocket: @Sendable () -> Int32?
    private let initialBackoff: TimeInterval
    private let maxBackoff: TimeInterval
    private let subscribeTimeout: TimeInterval
    private let unavailableThreshold: Int
    private let onEvent: @Sendable (String) -> Void

    init(socketPath: String? = nil, connectedFD: Int32? = nil,
         connectSocket: (@Sendable () -> Int32?)? = nil,
         initialBackoff: TimeInterval = 1.0, maxBackoff: TimeInterval = 4.0,
         subscribeTimeout: TimeInterval = 2.0, unavailableThreshold: Int = 3,
         onEvent: @escaping @Sendable (String) -> Void) {
        let envPath = ProcessInfo.processInfo.environment["USBMUXD_SOCKET_ADDRESS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPath = (socketPath ?? ((envPath?.isEmpty == false) ? envPath! : "/var/run/usbmuxd"))
        self.socketPath = resolvedPath
        self.initialBackoff = max(0.01, initialBackoff)
        self.maxBackoff = max(self.initialBackoff, maxBackoff)
        self.subscribeTimeout = max(0.02, subscribeTimeout)
        self.unavailableThreshold = max(1, unavailableThreshold)
        self.onEvent = onEvent
        if let connectSocket {
            self.openRawSocket = connectSocket
        } else {
            self.openRawSocket = { Self.connectUnixSocket(path: resolvedPath) }
        }
        if let connectedFD {
            state.withLock { $0.fd = connectedFD }
            Thread.detachNewThread { [self] in
                self.consumeSingleConnection(connectedFD)
            }
        } else {
            Thread.detachNewThread { [self] in
                self.reconnectLoop()
            }
        }
    }

    deinit {
        stop()
    }

    func stop() {
        let fd = state.withLock { current -> Int32 in
            current.stopped = true
            let active = current.fd
            current.fd = -1
            return active
        }
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    private var isStopped: Bool {
        state.withLock { $0.stopped }
    }

    private func releaseSocket(_ fd: Int32) {
        let shouldClose = state.withLock { current -> Bool in
            if current.fd == fd {
                current.fd = -1
            }
            return true
        }
        if shouldClose {
            Darwin.close(fd)
        }
    }

    private func reconnectLoop() {
        var backoffSeconds = initialBackoff
        var needsFullResyncOnSubscribe = false
        var consecutiveFailures = 0
        var reportedUnavailable = false
        var nextTag: UInt32 = 1

        while !isStopped {
            let tag = nextTag
            nextTag = nextTag &+ 1
            if nextTag == 0 { nextTag = 1 }

            var subscribed = false
            if let fd = openRawSocket() {
                let registered = state.withLock { current -> Bool in
                    if current.stopped {
                        return false
                    }
                    current.fd = fd
                    return true
                }
                guard registered else {
                    Darwin.close(fd)
                    return
                }

                if Self.performListenHandshake(fd: fd, expectedTag: tag, timeout: subscribeTimeout) && !isStopped {
                    subscribed = true
                    let isResubscribe = needsFullResyncOnSubscribe
                    needsFullResyncOnSubscribe = true
                    consecutiveFailures = 0
                    backoffSeconds = initialBackoff
                    if reportedUnavailable {
                        reportedUnavailable = false
                        onEvent("Recovered")
                    }
                    // Notify Reconnected strictly after usbmuxd confirmed Result(Number == 0) for this Listen tag.
                    if isResubscribe {
                        onEvent("Reconnected")
                    }
                    readPackets(from: fd)
                }
                releaseSocket(fd)
            }

            if isStopped { return }

            if !subscribed {
                needsFullResyncOnSubscribe = true
                consecutiveFailures += 1
                if consecutiveFailures >= unavailableThreshold && !reportedUnavailable {
                    reportedUnavailable = true
                    onEvent("Unavailable")
                }
            }
            Thread.sleep(forTimeInterval: backoffSeconds)
            if !subscribed {
                backoffSeconds = min(backoffSeconds * 2.0, maxBackoff)
            }
        }
    }

    private func consumeSingleConnection(_ fd: Int32) {
        defer {
            releaseSocket(fd)
        }
        guard Self.performListenHandshake(fd: fd, expectedTag: 1, timeout: subscribeTimeout) else { return }
        readPackets(from: fd)
    }

    private func readPackets(from fd: Int32) {
        while !isStopped {
            guard let header = Self.readExact(fd: fd, count: 16) else { return }
            let totalLength = header.withUnsafeBytes { raw -> UInt32 in
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            }
            guard totalLength >= 16, totalLength <= 1_048_576 else { return }
            let bodyLength = Int(totalLength - 16)
            guard bodyLength > 0, let body = Self.readExact(fd: fd, count: bodyLength) else { continue }
            switch Self.classifyIncomingPacket(body) {
            case .event(let event):
                onEvent(event)
            case .rejected:
                return
            case .ignore:
                continue
            }
        }
    }

    static func makeListenPacket(tag: UInt32 = 1) -> Data? {
        let payload: [String: Any] = [
            "MessageType": "Listen",
            "BundleID": "local.unfairplay.desk",
            "ClientVersionString": "UnfairPlayDesk",
            "ProgName": "UnfairPlay",
            "kLibUSBMuxVersion": 3
        ]
        guard let body = try? PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0) else {
            return nil
        }
        var header = Data(count: 16)
        header.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(16 + body.count).littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 4, as: UInt32.self)
            raw.storeBytes(of: UInt32(8).littleEndian, toByteOffset: 8, as: UInt32.self)
            raw.storeBytes(of: tag.littleEndian, toByteOffset: 12, as: UInt32.self)
        }
        return header + body
    }

    private enum IncomingPacket {
        case event(String)
        case rejected
        case ignore
    }

    private static func isStrictZeroResult(_ plist: [String: Any]) -> Bool {
        guard let num = plist["Number"] as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(num as CFNumber) else {
            return false
        }
        return num.int64Value == 0
    }

    private static func classifyIncomingPacket(_ body: Data) -> IncomingPacket {
        guard let plist = (try? PropertyListSerialization.propertyList(from: body, options: [], format: nil)) as? [String: Any],
              let messageType = plist["MessageType"] as? String else {
            return .ignore
        }
        switch messageType {
        case "Attached", "Detached", "Paired":
            return .event(messageType)
        case "Result":
            return isStrictZeroResult(plist) ? .ignore : .rejected
        default:
            return .ignore
        }
    }

    static func parseRelevantEvent(_ body: Data) -> String? {
        if case .event(let name) = classifyIncomingPacket(body) {
            return name
        }
        return nil
    }

    private static func setSocketTimeout(fd: Int32, seconds: TimeInterval) {
        let clamped = max(0, seconds)
        let whole = Int(clamped)
        let micros = Int32(((clamped - Double(whole)) * 1_000_000).rounded())
        var tv = timeval(tv_sec: whole, tv_usec: min(999_999, max(0, micros)))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func performListenHandshake(fd: Int32, expectedTag: UInt32, timeout: TimeInterval) -> Bool {
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.001, timeout)
        guard let packet = makeListenPacket(tag: expectedTag),
              writeAll(fd: fd, data: packet, deadline: deadline) else {
            return false
        }
        guard let header = readExact(fd: fd, count: 16, deadline: deadline) else {
            return false
        }
        let (totalLength, version, kind, replyTag) = header.withUnsafeBytes { raw -> (UInt32, UInt32, UInt32, UInt32) in
            (
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)),
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            )
        }
        guard totalLength > 16, totalLength <= 1_048_576,
              version == 1, kind == 8, replyTag == expectedTag else {
            return false
        }
        guard let body = readExact(fd: fd, count: Int(totalLength - 16), deadline: deadline),
              let plist = (try? PropertyListSerialization.propertyList(from: body, options: [], format: nil)) as? [String: Any],
              plist["MessageType"] as? String == "Result",
              isStrictZeroResult(plist) else {
            return false
        }
        // Clear read/write timeouts after subscription confirmation so idle listening blocks cleanly with zero polling.
        setSocketTimeout(fd: fd, seconds: 0)
        return true
    }

    private static func connectUnixSocket(path: String) -> Int32? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard !utf8.isEmpty, utf8.count <= maxLen else { return nil }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<utf8.count { dest[i] = utf8[i] }
            }
        }
        let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + utf8.count)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private static func writeAll(fd: Int32, data: Data, deadline: TimeInterval? = nil) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                if let deadline {
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    if remaining <= 0 { return false }
                    setSocketTimeout(fd: fd, seconds: max(0.001, remaining))
                }
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 { return false }
                offset += written
            }
            if let deadline, ProcessInfo.processInfo.systemUptime > deadline {
                return false
            }
            return true
        }
    }

    private static func readExact(fd: Int32, count: Int, deadline: TimeInterval? = nil) -> Data? {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < count {
                if let deadline {
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    if remaining <= 0 { return false }
                    setSocketTimeout(fd: fd, seconds: max(0.001, remaining))
                }
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            if let deadline, ProcessInfo.processInfo.systemUptime > deadline {
                return false
            }
            return true
        }
        return ok ? data : nil
    }
}

// One app-wide subscription, created lazily the first time the device page opens.
// Combines IOKit USB hotplug notifications with usbmuxd Attached/Detached/Paired events.
final class DeviceUSBMonitor {
    @MainActor static let shared = DeviceUSBMonitor()

    private let port: IONotificationPortRef
    private var attached: io_iterator_t = 0
    private var detached: io_iterator_t = 0
    private var connected = Set<UInt64>()
    private var muxStream: USBMuxEventStream?
    private var followUpScan: DispatchWorkItem?
    private let signalSubject = PassthroughSubject<DeviceMonitorSignal, Never>()

    var signals: AnyPublisher<DeviceMonitorSignal, Never> {
        signalSubject.eraseToAnyPublisher()
    }

    var events: AnyPublisher<Void, Never> {
        signalSubject
            .filter { $0 == .changed }
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    private init?() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        guard Self.register(port, kIOFirstMatchNotification, &attached),
              Self.register(port, kIOTerminatedNotification, &detached) else { return nil }
        _ = drain(attached)
        _ = drain(detached)
        let startedAt = ProcessInfo.processInfo.systemUptime
        let sawReconnect = OSAllocatedUnfairLock(initialState: false)
        muxStream = USBMuxEventStream { event in
            let signal: DeviceMonitorSignal
            switch event {
            case "Unavailable":
                signal = .degraded
            case "Recovered":
                signal = .recovered
            case "Reconnected":
                sawReconnect.withLock { $0 = true }
                signal = .changed
            case "Attached":
                if !sawReconnect.withLock({ $0 }) && (ProcessInfo.processInfo.systemUptime - startedAt) < 0.15 {
                    // Ignore only the first Listen connection's initial Attached snapshot dump,
                    // since startMonitoring already performs the initial device scan.
                    return
                }
                signal = .changed
            default:
                signal = .changed
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DeviceUSBMonitor.shared?.signalSubject.send(signal)
                }
            }
        }
    }

    deinit {
        followUpScan?.cancel()
        muxStream?.stop()
        if attached != 0 { IOObjectRelease(attached) }
        if detached != 0 { IOObjectRelease(detached) }
        IONotificationPortDestroy(port)
    }

    private static func register(_ port: IONotificationPortRef, _ event: String,
                                 _ iterator: inout io_iterator_t) -> Bool {
        let filter: [String: Any] = [
            kIOProviderClassKey: kIOUSBHostDeviceClassName,
            kIOPropertyMatchKey: [kUSBVendorID: kIOUSBAppleVendorID]
        ]
        return IOServiceAddMatchingNotification(port, event, filter as CFDictionary, { _, iterator in
            MainActor.assumeIsolated {
                guard let monitor = DeviceUSBMonitor.shared else { return }
                let isAttach = iterator == monitor.attached
                guard monitor.drain(iterator) else { return }
                monitor.signalSubject.send(.changed)
                if isAttach {
                    monitor.schedulePostAttachFollowUp()
                }
            }
        }, nil, &iterator) == KERN_SUCCESS
    }

    private func schedulePostAttachFollowUp() {
        followUpScan?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                DeviceUSBMonitor.shared?.signalSubject.send(.changed)
            }
        }
        followUpScan = work
        // Cover cold-plug USB hubs where IOKit matches before usbmuxd finishes registration.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1800), execute: work)
    }

    private func drain(_ iterator: io_iterator_t) -> Bool {
        var changed = false
        while true {
            let device = IOIteratorNext(iterator)
            guard device != 0 else { return changed }
            defer { IOObjectRelease(device) }
            var id: UInt64 = 0
            let hasID = IORegistryEntryGetRegistryEntryID(device, &id) == KERN_SUCCESS
            if iterator == detached, hasID, connected.remove(id) != nil {
                // The product property can disappear before the termination callback.
                changed = true
            } else if Self.isMobileDevice(device) {
                if iterator == attached && hasID { connected.insert(id) }
                changed = true
            }
        }
    }

    private static func isMobileDevice(_ device: io_service_t) -> Bool {
        for key in [kUSBProductString, "USB Product Name"] {
            if let name = IORegistryEntryCreateCFProperty(device, key as CFString, nil, 0)?.takeRetainedValue() as? String,
               isMobileProduct(name) { return true }
        }
        // During enumeration the registry name may be available before the product string.
        var bytes = [CChar](repeating: 0, count: MemoryLayout<io_name_t>.size)
        guard IORegistryEntryGetName(device, &bytes) == KERN_SUCCESS else { return false }
        let name = String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return isMobileProduct(name)
    }

    static func isMobileProduct(_ name: String) -> Bool {
        ["iPhone", "iPad", "iPod"].contains { name.hasPrefix($0) }
    }
}
