import Foundation

extension Notification.Name {
    package static let networkSharesChanged = Notification.Name("StrataNetworkSharesChanged")
}

/// A durable NetFS destination. macOS owns the mount and login. Neither the mount point nor
/// a Strata file cache is part of a saved share.
package nonisolated struct SavedShare: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let address: ShareAddress
    package let customName: String?

    package var name: String {
        if let customName { return customName }
        let url = address.url
        let host = url.host() ?? ""
        let port = url.port.map { ":\($0)" } ?? ""
        let user = url.user().map { $0 + "@" } ?? ""
        return user + host + port + url.path(percentEncoded: false)
    }
}

/// Saved profiles are independent of the sheet's bounded recent-address history. A pending
/// edit only replaces what the user actually edited, even if another window finishes first.
@MainActor package final class NetworkShareStore {
    private let preferences: Prefs
    private let notifications: NotificationCenter
    private let key = "networkShares"
    private var cached: (data: Data, shares: [SavedShare])?

    package init(preferences: Prefs, notifications: NotificationCenter) {
        self.preferences = preferences
        self.notifications = notifications
    }

    package var all: [SavedShare] { (try? read()) ?? [] }

    private func read() throws -> [SavedShare] {
        guard let value = preferences.defaults.object(forKey: key) else { return [] }
        guard let data = value as? Data else { throw CocoaError(.fileReadCorruptFile) }
        if let cached, cached.data == data { return cached.shares }
        guard let shares = try? JSONDecoder().decode([SavedShare].self, from: data),
              Set(shares.map(\.id)).count == shares.count,
              Set(shares.map(\.address.key)).count == shares.count else { throw CocoaError(.fileReadCorruptFile) }
        cached = (data, shares)
        return shares
    }

    package struct Save {
        fileprivate let store: NetworkShareStore
        fileprivate let before: [SavedShare]
        fileprivate let requested: ShareAddress
        fileprivate let editing: SavedShare?
        fileprivate let name: String?

        fileprivate func validate(_ address: ShareAddress, in shares: [SavedShare]) throws {
            guard let editing else { return }
            guard shares.contains(editing) else { throw RemoteError.unknownServer }
            if let other = shares.first(where: { $0.address.key == address.key && $0.id != editing.id }) {
                throw RemoteError.exists(other.name)
            }
        }

        /// A host-only request can resolve to a particular share in the native chooser.
        /// Compare the final address against both snapshots, leaving unrelated edits intact.
        @discardableResult
        package func finish(_ selected: ShareAddress? = nil) throws -> SavedShare {
            let address = selected ?? requested
            guard address == requested || requested.resolvingSelection(address) == address else { throw CocoaError(.fileReadInvalidFileName) }
            var shares = try store.read()
            try validate(address, in: shares)
            let previous = before.first { $0.address.key == address.key }
            let current = shares.first { $0.address.key == address.key }
            if editing == nil, previous != current {
                // Two independent connects may have added the same address. Never overwrite the winner.
                if previous == nil, let current, name == nil || name == current.customName { return current }
                throw RemoteError.unknownServer
            }
            let original = editing ?? current
            let customName = editing == nil ? name ?? current?.customName : name
            let share = SavedShare(id: original?.id ?? UUID(), address: address, customName: customName)
            if let index = shares.firstIndex(where: { $0.id == share.id }) {
                guard shares[index] != share else { return share }
                shares[index] = share
            } else {
                shares.append(share)
            }
            try store.persist(shares)
            return share
        }
    }

    package func prepare(_ address: ShareAddress, name: String, editing: SavedShare?) throws -> Save {
        let shares = try read()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let save = Save(store: self, before: shares, requested: address, editing: editing, name: trimmed.isEmpty ? nil : trimmed)
        try save.validate(address, in: shares)
        return save
    }

    /// Removing a profile never ejects an in-use volume or erases a macOS credential.
    @discardableResult
    package func forget(_ share: SavedShare) -> Bool {
        do {
            var shares = try read()
            guard let index = shares.firstIndex(of: share) else { return false }
            shares.remove(at: index)
            try persist(shares)
            return true
        } catch { return false }
    }

    private func persist(_ shares: [SavedShare]) throws {
        preferences.defaults.set(try JSONEncoder().encode(shares), forKey: key)
        notifications.post(name: .networkSharesChanged, object: self)
    }
}
