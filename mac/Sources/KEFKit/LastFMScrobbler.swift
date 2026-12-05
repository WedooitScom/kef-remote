import Foundation
import Observation
import os

/// Scrobbling Last.fm : suit l'état de l'enceinte, applique les règles (`ScrobbleTracker`),
/// envoie « en cours de lecture » et les scrobbles, garde une file hors ligne.
///
/// Identifiants (clé d'API, shared secret, clé de session, nom d'utilisateur) : Trousseau
/// uniquement (`LastFMSecretStore`). En développement, `LASTFM_API_KEY` / `LASTFM_API_SECRET`
/// servent de repli si le Trousseau n'a pas de clé. Préférences non secrètes (interrupteur,
/// sources) : UserDefaults. Aucun appel réseau quand `networkAllowed` est faux (mode démo).
@MainActor
@Observable
public final class LastFMScrobbler {
    public enum AuthState: Equatable, Sendable {
        case idle
        case requestingToken
        /// Jeton obtenu : l'utilisateur doit autoriser l'app sur cette page.
        case awaitingAuthorization(URL)
    }

    public private(set) var session: LastFMSession?
    public private(set) var authState: AuthState = .idle
    public private(set) var pendingCount = 0
    public private(set) var lastScrobble: ScrobbleEntry?
    public private(set) var lastScrobbleDate: Date?
    /// Dernière erreur (affichée dans Réglages), effacée au prochain envoi réussi.
    public private(set) var lastError: String?
    public private(set) var isFlushing = false
    /// Faux en mode démo : Last.fm n'est jamais contacté.
    public let networkAllowed: Bool

    /// Envoyer les écoutes (préférence non secrète).
    public var isEnabled: Bool {
        didSet {
            defaults?.set(isEnabled, forKey: Self.enabledKey)
            if !isEnabled { tracker = ScrobbleTracker() }
        }
    }

    /// Provenances envoyées à Last.fm.
    public var enabledCategories: Set<ScrobbleCategory> {
        didSet { defaults?.set(enabledCategories.map(\.rawValue).sorted(), forKey: Self.categoriesKey) }
    }

    public var isConnected: Bool { session != nil }
    public var username: String? { session?.username }

    /// Identifiants effectifs : Trousseau, sinon variables d'environnement (développement).
    public var credentials: LastFMCredentials? {
        let key = stored[.apiKey] ?? environment["LASTFM_API_KEY"]
        let secret = stored[.apiSecret] ?? environment["LASTFM_API_SECRET"]
        guard let key, let secret else { return nil }
        let creds = LastFMCredentials(apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines),
                                      apiSecret: secret.trimmingCharacters(in: .whitespacesAndNewlines))
        return creds.isComplete ? creds : nil
    }

    /// Vrai si la clé ou le secret viennent des variables d'environnement.
    public var usesEnvironmentCredentials: Bool {
        (stored[.apiKey] == nil && environment["LASTFM_API_KEY"] != nil)
            || (stored[.apiSecret] == nil && environment["LASTFM_API_SECRET"] != nil)
    }

    /// Clé d'API enregistrée dans le Trousseau (pour pré-remplir le champ).
    public var storedAPIKey: String { stored[.apiKey] ?? "" }
    public var hasStoredSecret: Bool { stored[.apiSecret] != nil }

    public static let enabledKey = "lastfm.enabled"
    public static let categoriesKey = "lastfm.categories"

    /// Sondage d'auth.getSession pendant l'autorisation dans le navigateur.
    public var authPollInterval: Duration = .seconds(5)
    public var authPollLimit = 60
    /// Nouvel essai après une panne passagère : 1 min, doublé jusqu'à 30 min.
    public var retryDelays: (min: Duration, max: Duration) = (.seconds(60), .seconds(1800))
    /// Observation périodique (fait avancer le compteur d'écoute).
    public static let tickInterval: Duration = .seconds(5)

    @ObservationIgnored private let secrets: any LastFMSecretStore
    /// Copie en mémoire du Trousseau (lu une fois, mise à jour à chaque écriture).
    private var stored: [LastFMSecret: String] = [:]
    @ObservationIgnored private let transport: any LastFMTransport
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let environment: [String: String]
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var queue: ScrobbleQueue
    @ObservationIgnored private var tracker = ScrobbleTracker()
    @ObservationIgnored private var authTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var retryDelay: Duration?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private weak var store: SpeakerStore?

    private static let log = Logger(subsystem: "fr.wedooit.kefremote", category: "lastfm")

    public init(secrets: any LastFMSecretStore = KeychainSecretStore(),
                transport: any LastFMTransport = URLSessionLastFMTransport(),
                queueURL: URL? = ScrobbleQueue.defaultURL(),
                defaults: UserDefaults? = .standard,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                networkAllowed: Bool = true,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.secrets = secrets
        self.transport = transport
        self.defaults = defaults
        self.environment = environment
        self.networkAllowed = networkAllowed
        self.now = now
        queue = ScrobbleQueue(fileURL: queueURL)
        isEnabled = defaults?.object(forKey: Self.enabledKey) as? Bool ?? true
        if let raw = defaults?.stringArray(forKey: Self.categoriesKey) {
            enabledCategories = Set(raw.compactMap(ScrobbleCategory.init(rawValue:)))
        } else {
            enabledCategories = ScrobbleCategory.defaultEnabled
        }
        // Une seule lecture du Trousseau au lancement (macOS peut demander l'accès).
        var values: [LastFMSecret: String] = [:]
        for item in LastFMSecret.allCases { values[item] = secrets.value(for: item) }
        stored = values
        if let key = values[.sessionKey] {
            session = LastFMSession(username: values[.username] ?? "", key: key)
        }
        pendingCount = queue.count
    }

    private var client: LastFMClient? {
        credentials.map { LastFMClient(credentials: $0, transport: transport) }
    }

    // MARK: - Identifiants

    /// Enregistre la clé d'API et le shared secret dans le Trousseau. Un secret vide garde
    /// celui déjà enregistré. Changer de clé invalide la session (liée à la clé).
    public func saveCredentials(apiKey: String, apiSecret: String) {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyChanged = key != storedAPIKey
        do {
            try writeSecret(key, for: .apiKey)
            if !secret.isEmpty { try writeSecret(secret, for: .apiSecret) }
            if key.isEmpty { try writeSecret(nil, for: .apiSecret) }
            if keyChanged && session != nil { try clearSession() }
            lastError = nil
        } catch {
            lastError = describe(error)
        }
    }

    // MARK: - Connexion (authentification desktop)

    /// Demande un jeton et renvoie la page d'autorisation à ouvrir dans le navigateur ;
    /// sonde ensuite auth.getSession jusqu'à l'autorisation.
    @discardableResult
    public func beginAuthorization() async -> URL? {
        guard networkAllowed else { return nil }
        guard let client else {
            lastError = describe(LastFMError.missingCredentials)
            return nil
        }
        cancelAuthorization()
        authState = .requestingToken
        lastError = nil
        do {
            let token = try await client.getToken()
            guard authState == .requestingToken else { return nil }
            let url = client.authorizationURL(token: token)
            authState = .awaitingAuthorization(url)
            pollSession(token: token, client: client)
            return url
        } catch {
            authState = .idle
            lastError = describe(error)
            return nil
        }
    }

    /// « J'ai autorisé » : tente tout de suite d'obtenir la session.
    public func completeAuthorization() {
        guard case .awaitingAuthorization(let url) = authState, let client,
              let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "token" })?.value
        else { return }
        Task { _ = await tryGetSession(token: token, client: client, quiet: false) }
    }

    public func cancelAuthorization() {
        authTask?.cancel()
        authTask = nil
        if authState != .idle { authState = .idle }
    }

    private func pollSession(token: String, client: LastFMClient) {
        authTask?.cancel()
        let interval = authPollInterval
        let limit = authPollLimit
        authTask = Task { [weak self] in
            for _ in 0..<limit {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, case .awaitingAuthorization = self.authState else { return }
                if await self.tryGetSession(token: token, client: client, quiet: true) { return }
            }
            guard !Task.isCancelled, let self, case .awaitingAuthorization = self.authState else { return }
            self.authState = .idle
            self.lastError = describe(LastFMError.api(code: 15, message: ""))
        }
    }

    /// Renvoie vrai quand la tentative est terminée (succès ou échec définitif).
    private func tryGetSession(token: String, client: LastFMClient, quiet: Bool) async -> Bool {
        do {
            let session = try await client.getSession(token: token)
            guard case .awaitingAuthorization = authState else { return true }
            try writeSecret(session.key, for: .sessionKey)
            try writeSecret(session.username, for: .username)
            self.session = session
            authTask?.cancel()
            authTask = nil
            authState = .idle
            lastError = nil
            Task { await flush() }
            return true
        } catch LastFMError.api(code: 14, message: _) where quiet {
            return false                      // pas encore autorisé : on continue de sonder
        } catch let error as LastFMError where quiet && error.disposition == .retryLater {
            return false
        } catch {
            lastError = describe(error)
            // Pas encore autorisé, ou panne passagère : le sondage continue.
            if case LastFMError.api(code: 14, message: _) = error { return false }
            if (error as? LastFMError)?.disposition == .retryLater { return false }
            authTask?.cancel()
            authState = .idle
            return true
        }
    }

    /// Se déconnecter : efface la clé de session du Trousseau (la file est conservée).
    public func disconnect() {
        cancelAuthorization()
        do {
            try clearSession()
            lastError = nil
        } catch {
            lastError = describe(error)
        }
    }

    /// Écrit dans le Trousseau puis met à jour la copie en mémoire.
    private func writeSecret(_ value: String?, for item: LastFMSecret) throws {
        try secrets.set(value, for: item)
        stored[item] = (value?.isEmpty ?? true) ? nil : value
    }

    private func clearSession() throws {
        session = nil
        tracker = ScrobbleTracker()
        try writeSecret(nil, for: .sessionKey)
        try writeSecret(nil, for: .username)
    }

    // MARK: - Suivi de la lecture

    /// Suit l'enceinte : à chaque changement d'état et toutes les 5 s (compteur d'écoute).
    public func attach(to store: SpeakerStore) {
        self.store = store
        observeStore()
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard let self else { return }
                self.tick()
            }
        }
        if networkAllowed, isConnected, !queue.isEmpty { Task { await flush() } }
    }

    private func observeStore() {
        withObservationTracking {
            tick()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStore() }
        }
    }

    private func tick() {
        guard let store else { return }
        observe(store.snapshot, isOnline: store.status.isOnline)
    }

    /// Applique une observation de l'enceinte (exposé pour les tests).
    public func observe(_ snapshot: SpeakerSnapshot, isOnline: Bool, at date: Date? = nil) {
        let date = date ?? now()
        var track: ScrobbleTrack?
        if isEnabled, isConnected, isOnline, snapshot.isOn {
            let category = ScrobbleCategory.of(source: snapshot.source, player: snapshot.player)
            if enabledCategories.contains(category) {
                track = ScrobbleTrack.from(player: snapshot.player, source: snapshot.source)
            }
        }
        let playing = snapshot.isPlaying && isOnline
        for action in tracker.observe(track, isPlaying: playing, at: date) {
            switch action {
            case .nowPlaying(let entry): sendNowPlaying(entry)
            case .scrobble(let entry): enqueue(entry)
            }
        }
    }

    private func sendNowPlaying(_ entry: ScrobbleEntry) {
        guard networkAllowed, let client, let key = session?.key else { return }
        Task {
            do {
                try await client.updateNowPlaying(entry, sessionKey: key)
            } catch let error as LastFMError {
                // « En cours » n'est pas mis en file : seules les erreurs d'identifiants comptent.
                if error.disposition == .reauthenticate || error.disposition == .fixCredentials { handle(error) }
            } catch {}
        }
    }

    /// Ajoute un scrobble à la file (persistée) et tente l'envoi.
    public func enqueue(_ entry: ScrobbleEntry) {
        enqueueWithoutFlush(entry)
        guard networkAllowed else { return }
        Task { await flush() }
    }

    func enqueueWithoutFlush(_ entry: ScrobbleEntry) {
        queue.append(entry)
        pendingCount = queue.count
    }

    // MARK: - Envoi

    /// Envoie la file par lots de 50. Ne fait rien si un envoi est déjà en cours.
    public func flush() async {
        guard networkAllowed, !isFlushing, let key = session?.key else { return }
        guard let client else {
            lastError = describe(LastFMError.missingCredentials)
            return
        }
        isFlushing = true
        defer {
            isFlushing = false
            pendingCount = queue.count
        }
        if queue.prune(now: now()) > 0 { pendingCount = queue.count }
        while !queue.isEmpty, session?.key == key {
            let batch = queue.nextBatch()
            do {
                let result = try await client.scrobble(batch, sessionKey: key)
                // Acceptés ou ignorés par Last.fm : définitif dans les deux cas.
                queue.remove(batch)
                pendingCount = queue.count
                if result.accepted > 0, let last = batch.last {
                    lastScrobble = last
                    lastScrobbleDate = now()
                }
                lastError = result.ignored > 0 && result.accepted == 0
                    ? localized("Écoutes ignorées par Last.fm : \(result.ignored)") : nil
                retryDelay = nil
            } catch {
                let error = error as? LastFMError ?? .network(describe(error))
                if error.disposition == .drop {
                    Self.log.error("Lot Last.fm abandonné : \(String(describing: error), privacy: .public)")
                    queue.remove(batch)
                    pendingCount = queue.count
                    lastError = describe(error)
                    continue
                }
                handle(error)
                return
            }
        }
    }

    private func handle(_ error: LastFMError) {
        lastError = describe(error)
        switch error.disposition {
        case .retryLater: scheduleRetry()
        case .reauthenticate:
            // Session invalide : il faut se reconnecter ; la file attend.
            if case .api(9, _) = error { try? clearSession() }
        case .fixCredentials, .drop: break
        }
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        let delay = retryDelay.map { min($0 * 2, retryDelays.max) } ?? retryDelays.min
        retryDelay = delay
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            await self.flush()
        }
    }

    /// Délai du prochain essai (tests).
    public var nextRetryDelay: Duration? { retryTask == nil ? nil : retryDelay }

    /// File d'attente (lecture seule, tests et Réglages).
    public var pending: [ScrobbleEntry] { queue.items }
}
