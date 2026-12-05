import Foundation
import os
import Security

// MARK: - Identifiants (Trousseau)

/// Éléments conservés dans le Trousseau (jamais dans UserDefaults ni dans un fichier).
public enum LastFMSecret: String, CaseIterable, Sendable {
    case apiKey = "api-key"
    case apiSecret = "api-secret"
    case sessionKey = "session-key"
    case username
}

/// Stockage des identifiants Last.fm (Trousseau dans l'app, mémoire dans les tests).
public protocol LastFMSecretStore: Sendable {
    func value(for item: LastFMSecret) -> String?
    /// `nil` ou chaîne vide : supprime l'élément.
    func set(_ value: String?, for item: LastFMSecret) throws
}

/// Trousseau de session macOS : mots de passe génériques (`kSecClassGenericPassword`)
/// d'un service propre à l'app, un compte par élément.
public struct KeychainSecretStore: LastFMSecretStore {
    public static let defaultService = "fr.wedooit.kefremote.lastfm"
    public let service: String

    public init(service: String = KeychainSecretStore.defaultService) {
        self.service = service
    }

    private func query(_ item: LastFMSecret) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: item.rawValue]
    }

    public func value(for item: LastFMSecret) -> String? {
        var q = query(item)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ value: String?, for item: LastFMSecret) throws {
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query(item) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
            return
        }
        let data = Data(value.utf8)
        let update = SecItemUpdate(query(item) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError(status: update) }
        var add = query(item)
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "KEF Remote — Last.fm (\(item.rawValue))"
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

public struct KeychainError: LocalizedError, Equatable {
    public var status: OSStatus

    public var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
        return localized("Trousseau : \(message)")
    }
}

/// Stockage en mémoire (tests, mode démo).
public final class InMemorySecretStore: LastFMSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [LastFMSecret: String]

    public init(_ values: [LastFMSecret: String] = [:]) {
        self.values = values
    }

    public func value(for item: LastFMSecret) -> String? { lock.withLock { values[item] } }

    public func set(_ value: String?, for item: LastFMSecret) throws {
        lock.withLock { values[item] = (value?.isEmpty ?? true) ? nil : value }
    }
}

// MARK: - File d'attente hors ligne

/// Scrobbles en attente d'envoi, conservés dans un fichier JSON (artiste, titre, album,
/// durée, timestamp : aucune donnée secrète). Écriture atomique à chaque changement.
public struct ScrobbleQueue: Sendable {
    /// Last.fm refuse les scrobbles de plus de 14 jours.
    public static let maxAge: TimeInterval = 14 * 24 * 3600
    /// Garde-fou contre une file qui grossirait sans fin.
    public static let capacity = 2000

    public let fileURL: URL?
    public private(set) var items: [ScrobbleEntry] = []

    private static let log = Logger(subsystem: "fr.wedooit.kefremote", category: "lastfm")

    /// `~/Library/Application Support/KEF Remote/lastfm-queue.json`
    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("KEF Remote", isDirectory: true).appendingPathComponent("lastfm-queue.json")
    }

    /// `fileURL == nil` : file en mémoire seulement.
    public init(fileURL: URL?) {
        self.fileURL = fileURL
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        do {
            items = try JSONDecoder().decode([ScrobbleEntry].self, from: data)
        } catch {
            Self.log.error("File Last.fm illisible : \(error.localizedDescription, privacy: .public)")
        }
    }

    public var count: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }

    public mutating func append(_ entry: ScrobbleEntry) {
        guard !items.contains(entry) else { return }
        items.append(entry)
        if items.count > Self.capacity { items.removeFirst(items.count - Self.capacity) }
        save()
    }

    /// Premier lot à envoyer (au plus `limit`, dans l'ordre chronologique).
    public func nextBatch(limit: Int = LastFMClient.batchLimit) -> [ScrobbleEntry] {
        Array(items.prefix(limit))
    }

    /// Retire des éléments envoyés (ou abandonnés).
    public mutating func remove(_ entries: [ScrobbleEntry]) {
        let set = Set(entries)
        items.removeAll { set.contains($0) }
        save()
    }

    /// Oublie les scrobbles trop anciens pour être acceptés. Renvoie le nombre retiré.
    @discardableResult
    public mutating func prune(now: Date) -> Int {
        let limit = Int(now.timeIntervalSince1970 - Self.maxAge)
        let before = items.count
        items.removeAll { $0.timestamp < limit }
        if items.count != before { save() }
        return before - items.count
    }

    private func save() {
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(items).write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("Écriture de la file Last.fm impossible : \(error.localizedDescription, privacy: .public)")
        }
    }
}
