import CryptoKit
import Foundation

// Client minimal de l'API Last.fm 2.0 (https://www.last.fm/api) : authentification
// « desktop » (auth.getToken → autorisation dans le navigateur → auth.getSession),
// track.updateNowPlaying et track.scrobble.
//
// Aucun identifiant n'est intégré à l'app : la clé d'API et le shared secret sont ceux
// de l'utilisateur (Réglages › Last.fm), conservés dans le Trousseau avec la clé de session.

/// Clé d'API et shared secret d'une application Last.fm (fournis par l'utilisateur).
public struct LastFMCredentials: Sendable, Equatable {
    public var apiKey: String
    public var apiSecret: String

    public init(apiKey: String, apiSecret: String) {
        self.apiKey = apiKey
        self.apiSecret = apiSecret
    }

    public var isComplete: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !apiSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Session Last.fm obtenue après autorisation (clé de session sans expiration).
public struct LastFMSession: Sendable, Equatable {
    public var username: String
    public var key: String

    public init(username: String, key: String) {
        self.username = username
        self.key = key
    }
}

/// Morceau envoyé à Last.fm (« now playing » ou scrobble).
public struct ScrobbleEntry: Codable, Sendable, Hashable {
    public var artist: String
    public var track: String
    public var album: String?
    /// Durée en secondes (si connue).
    public var duration: Int?
    /// Début de la lecture, en secondes depuis 1970 (UTC).
    public var timestamp: Int

    public init(artist: String, track: String, album: String? = nil, duration: Int? = nil, timestamp: Int) {
        self.artist = artist
        self.track = track
        self.album = album
        self.duration = duration
        self.timestamp = timestamp
    }
}

// MARK: - Erreurs

public enum LastFMError: Error, Equatable, Sendable {
    /// Erreur renvoyée par l'API (`{"error": 9, "message": "…"}`).
    case api(code: Int, message: String)
    /// Réponse HTTP sans corps d'erreur exploitable.
    case http(Int)
    /// Échec réseau (hors ligne, délai…).
    case network(String)
    case invalidResponse
    case missingCredentials
    case notConnected

    /// Ce qu'il faut faire après cette erreur.
    public enum Disposition: Equatable, Sendable {
        /// Panne passagère (réseau, service indisponible, limite de débit) : réessayer plus tard.
        case retryLater
        /// Session invalide ou révoquée : se reconnecter (la file est conservée).
        case reauthenticate
        /// Clé d'API ou secret refusés : corriger les identifiants (la file est conservée).
        case fixCredentials
        /// Requête refusée définitivement (paramètres invalides…) : abandonner ce lot.
        case drop
    }

    /// Codes : https://www.last.fm/api/errorcodes
    public var disposition: Disposition {
        switch self {
        case .network, .invalidResponse: .retryLater
        case .http(let status): status >= 500 || status == 429 ? .retryLater : .drop
        case .missingCredentials: .fixCredentials
        case .notConnected: .reauthenticate
        case .api(let code, _):
            switch code {
            case 8, 11, 16, 29: .retryLater          // échec du service, hors ligne, indisponible, débit
            case 4, 9, 14, 15: .reauthenticate       // authentification, session, jeton non autorisé / expiré
            case 10, 13, 26: .fixCredentials         // clé invalide, signature invalide, clé suspendue
            default: .drop
            }
        }
    }
}

extension LastFMError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .api(9, _): localized("Session Last.fm expirée : reconnectez-vous")
        case .api(10, _), .api(26, _): localized("Clé d'API Last.fm refusée")
        case .api(13, _): localized("Signature refusée : vérifiez le shared secret Last.fm")
        case .api(14, _): localized("Autorisation Last.fm pas encore accordée")
        case .api(15, _): localized("Autorisation Last.fm expirée : recommencez")
        case .api(29, _): localized("Last.fm limite les envois : nouvel essai plus tard")
        case .api(let code, let message):
            message.isEmpty ? localized("Erreur Last.fm \(code)") : localized("Erreur Last.fm \(code) : \(message)")
        case .http(let status): localized("Erreur HTTP \(status)")
        case .network(let message): message
        case .invalidResponse: localized("Réponse inattendue de Last.fm")
        case .missingCredentials: localized("Saisissez la clé d'API et le shared secret Last.fm")
        case .notConnected: localized("Non connecté à Last.fm")
        }
    }
}

// MARK: - Signature

public enum LastFMSignature {
    /// `api_sig` : paramètres triés par nom, concaténés `nomvaleur`, suivis du shared secret,
    /// hachés en MD5 (hexadécimal minuscule). `format` et `callback` ne sont pas signés.
    public static func sign(_ parameters: [String: String], secret: String) -> String {
        let payload = parameters
            .filter { $0.key != "format" && $0.key != "callback" }
            .sorted { $0.key < $1.key }
            .map { $0.key + $0.value }
            .joined() + secret
        return Insecure.MD5.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Corps `application/x-www-form-urlencoded` (caractères non réservés RFC 3986 seulement).
    public static func formBody(_ parameters: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
        allowed.insert(charactersIn: "-._~")
        let body = parameters.sorted { $0.key < $1.key }.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}

// MARK: - Transport

/// Envoi HTTP (injecté : URLSession dans l'app, faux transport dans les tests).
public protocol LastFMTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public struct URLSessionLastFMTransport: LastFMTransport {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

// MARK: - Client

/// Appels signés à l'API Last.fm (POST https, `format=json`).
public struct LastFMClient: Sendable {
    public static let endpoint = URL(string: "https://ws.audioscrobbler.com/2.0/")!
    /// Nombre maximal de scrobbles par requête (limite de l'API).
    public static let batchLimit = 50

    public let credentials: LastFMCredentials
    private let transport: any LastFMTransport

    public init(credentials: LastFMCredentials, transport: any LastFMTransport) {
        self.credentials = credentials
        self.transport = transport
    }

    /// Page d'autorisation à ouvrir dans le navigateur pour un jeton donné.
    public func authorizationURL(token: String) -> URL {
        var components = URLComponents(string: "https://www.last.fm/api/auth/")!
        components.queryItems = [URLQueryItem(name: "api_key", value: credentials.apiKey),
                                 URLQueryItem(name: "token", value: token)]
        return components.url!
    }

    /// Requête signée (exposée pour les tests).
    public func request(method: String, parameters: [String: String] = [:], sessionKey: String? = nil) -> URLRequest {
        var params = parameters
        params["method"] = method
        params["api_key"] = credentials.apiKey
        if let sessionKey { params["sk"] = sessionKey }
        params["api_sig"] = LastFMSignature.sign(params, secret: credentials.apiSecret)
        params["format"] = "json"
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("KEFRemote/1.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = LastFMSignature.formBody(params)
        return request
    }

    private func call(_ method: String, _ parameters: [String: String] = [:], sessionKey: String? = nil) async throws -> JSONValue {
        guard credentials.isComplete else { throw LastFMError.missingCredentials }
        let data: Data
        let status: Int
        do {
            (data, status) = try await transport.send(request(method: method, parameters: parameters, sessionKey: sessionKey))
        } catch let error as LastFMError {
            throw error
        } catch {
            throw LastFMError.network(describe(error))
        }
        return try Self.parse(data, status: status)
    }

    /// Analyse une réponse : erreur Last.fm (`error`/`message`) ou objet JSON.
    public static func parse(_ data: Data, status: Int) throws -> JSONValue {
        let json = try? JSONValue.parse(data)
        if let code = json?["error"]?.intValue {
            throw LastFMError.api(code: code, message: json?["message"]?.stringValue ?? "")
        }
        guard (200..<300).contains(status) else { throw LastFMError.http(status) }
        guard let json, json.objectValue != nil else { throw LastFMError.invalidResponse }
        return json
    }

    // MARK: Authentification

    public func getToken() async throws -> String {
        guard let token = try await call("auth.getToken")["token"]?.nonEmptyString else {
            throw LastFMError.invalidResponse
        }
        return token
    }

    /// Échange un jeton autorisé contre une session (erreur 14 tant que l'utilisateur n'a pas autorisé).
    public func getSession(token: String) async throws -> LastFMSession {
        let json = try await call("auth.getSession", ["token": token])
        guard let session = json["session"], let name = session["name"]?.nonEmptyString,
              let key = session["key"]?.nonEmptyString
        else { throw LastFMError.invalidResponse }
        return LastFMSession(username: name, key: key)
    }

    // MARK: Lecture

    public func updateNowPlaying(_ entry: ScrobbleEntry, sessionKey: String) async throws {
        var params = ["artist": entry.artist, "track": entry.track]
        if let album = entry.album { params["album"] = album }
        if let duration = entry.duration { params["duration"] = String(duration) }
        _ = try await call("track.updateNowPlaying", params, sessionKey: sessionKey)
    }

    /// Résultat d'un envoi groupé.
    public struct ScrobbleResult: Sendable, Equatable {
        public var accepted: Int
        public var ignored: Int
    }

    /// Envoie au plus `batchLimit` scrobbles (paramètres indexés `artist[i]`, `track[i]`…).
    public func scrobble(_ entries: [ScrobbleEntry], sessionKey: String) async throws -> ScrobbleResult {
        let json = try await call("track.scrobble", Self.scrobbleParameters(entries), sessionKey: sessionKey)
        return try Self.parseScrobbleResult(json, sent: entries.count)
    }

    public static func scrobbleParameters(_ entries: [ScrobbleEntry]) -> [String: String] {
        precondition(entries.count <= batchLimit, "au plus \(batchLimit) scrobbles par requête")
        var params: [String: String] = [:]
        for (i, entry) in entries.enumerated() {
            params["artist[\(i)]"] = entry.artist
            params["track[\(i)]"] = entry.track
            params["timestamp[\(i)]"] = String(entry.timestamp)
            if let album = entry.album { params["album[\(i)]"] = album }
            if let duration = entry.duration { params["duration[\(i)]"] = String(duration) }
        }
        return params
    }

    /// `{"scrobbles": {"@attr": {"accepted": 1, "ignored": 0}, …}}` (nombres ou chaînes).
    public static func parseScrobbleResult(_ json: JSONValue, sent: Int) throws -> ScrobbleResult {
        guard let attr = json["scrobbles"]?["@attr"] else { throw LastFMError.invalidResponse }
        func number(_ value: JSONValue?) -> Int? { value?.intValue ?? value?.stringValue.flatMap { Int($0) } }
        let accepted = number(attr["accepted"]) ?? 0
        let ignored = number(attr["ignored"]) ?? max(0, sent - accepted)
        return ScrobbleResult(accepted: accepted, ignored: ignored)
    }
}
