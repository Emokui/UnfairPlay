import Foundation

// All file actions in one window compete for the same presentation/selection.
// A late completion must never consume or cancel a newer request.
struct FileActionRequests {
    enum Kind: Equatable {
        case singleTrash, batchTrash(TrashSelection), report, download, device
    }

    private(set) var pending: Kind?
    private var token: UUID?
    private var cancelWork: (() -> Void)?

    mutating func begin(_ kind: Kind, onCancel: (() -> Void)? = nil) -> UUID {
        cancel()
        let id = UUID()
        pending = kind
        token = id
        cancelWork = onCancel
        return id
    }

    mutating func finish(_ id: UUID) -> Bool {
        guard token == id else { return false }
        token = nil
        pending = nil
        cancelWork = nil
        return true
    }

    mutating func cancel(_ kind: Kind? = nil) {
        guard let pending, kind == nil || kind == pending else { return }
        cancelWork?()
        cancelWork = nil
        token = nil
        self.pending = nil
    }
}
