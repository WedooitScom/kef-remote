import Foundation

// Règles de scrobbling, sans état réseau ni horloge réelle : testées seules, appliquées
// par `LastFMScrobbler`.

/// Provenance de la lecture, pour laisser l'utilisateur choisir ce qui est envoyé à Last.fm.
public enum ScrobbleCategory: String, CaseIterable, Sendable, Codable, Identifiable {
    /// Radio airable (Wi‑Fi).
    case radio
    /// Services qui savent scrobbler eux-mêmes (Spotify Connect, TIDAL Connect…).
    case connect
    /// Autre lecture en Wi‑Fi (AirPlay, Chromecast, UPnP / DLNA…).
    case streaming
    case bluetooth, tv, optic, coaxial, analog, usb

    public var id: String { rawValue }

    /// Activé tant que l'utilisateur n'a rien changé : tout, sauf les entrées physiques
    /// (rarement des métadonnées fiables, et la source a souvent son propre scrobbling).
    public var isEnabledByDefault: Bool {
        switch self {
        case .radio, .connect, .streaming: true
        case .bluetooth, .tv, .optic, .coaxial, .analog, .usb: false
        }
    }

    public static var defaultEnabled: Set<ScrobbleCategory> { Set(allCases.filter(\.isEnabledByDefault)) }

    public var label: String {
        switch self {
        case .radio: localized("Radios (Wi‑Fi)")
        case .connect: localized("Spotify Connect, TIDAL Connect…")
        case .streaming: localized("AirPlay, Chromecast, UPnP…")
        case .bluetooth: SpeakerSource.bluetooth.label
        case .tv: SpeakerSource.tv.label
        case .optic: SpeakerSource.optic.label
        case .coaxial: SpeakerSource.coaxial.label
        case .analog: SpeakerSource.analog.label
        case .usb: SpeakerSource.usb.label
        }
    }

    /// Services de streaming qui scrobblent déjà eux-mêmes quand le compte est relié à Last.fm.
    static let selfScrobblingServices = ["spotify", "tidal", "deezer", "qobuz", "amazon"]

    /// Catégorie de ce qui joue (entrée physique, sinon service Wi‑Fi).
    public static func of(source: SpeakerSource?, player: PlayerInfo) -> ScrobbleCategory {
        switch source {
        case .bluetooth: return .bluetooth
        case .tv: return .tv
        case .optic: return .optic
        case .coaxial: return .coaxial
        case .analog: return .analog
        case .usb: return .usb
        case .wifi, nil:
            if player.isAirableRadio || player.station != nil { return .radio }
            let service = (player.serviceID ?? "").lowercased()
            if selfScrobblingServices.contains(where: { service.contains($0) }) { return .connect }
            return .streaming
        }
    }
}

/// Morceau candidat au scrobbling, tiré de l'état de l'enceinte.
public struct ScrobbleTrack: Sendable, Equatable {
    public var artist: String
    public var title: String
    public var album: String?
    /// Durée en secondes ; `nil` pour un flux sans fin (radio).
    public var duration: Int?
    /// Station, service ou entrée : un changement de contexte n'est pas une fin de morceau.
    public var context: String

    public init(artist: String, title: String, album: String? = nil, duration: Int? = nil, context: String = "") {
        self.artist = artist
        self.title = title
        self.album = album
        self.duration = duration
        self.context = context
    }

    /// Identité (insensible à la casse) : même artiste, même titre, même contexte.
    public var identity: String {
        [artist, title, context].map { $0.lowercased() }.joined(separator: "\u{1F}")
    }

    public var isStream: Bool { duration == nil }

    func entry(timestamp: Int) -> ScrobbleEntry {
        ScrobbleEntry(artist: artist, track: title, album: album, duration: duration, timestamp: timestamp)
    }

    // MARK: Métadonnées fiables

    /// Valeurs de remplissage qui ne désignent pas un vrai artiste / titre.
    static let placeholders: Set<String> = [
        "unknown", "unknown artist", "unknown title", "inconnu", "artiste inconnu", "various artists",
        "n/a", "na", "-", "–", "—", "?", "advert", "advertisement", "publicité", "pub", "live", "radio",
    ]

    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !placeholders.contains(value.lowercased()) else { return nil }
        return value
    }

    /// Morceau à envoyer pour ce lecteur, ou `nil` si artiste + titre ne sont pas fiables
    /// (radio sans métadonnées, titre = nom de la station, URL, valeur de remplissage…).
    /// Sur une radio sans champ artiste, « Artiste - Titre » est découpé.
    public static func from(player: PlayerInfo, source: SpeakerSource?) -> ScrobbleTrack? {
        guard var title = clean(player.title) else { return nil }
        var artist = clean(player.artist)
        let station = player.station?.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isRadio = player.isAirableRadio || player.station != nil
        // Sur une radio, un « artiste » égal au nom de la station n'en est pas un.
        if let a = artist, let station, a.lowercased() == station { artist = nil }
        if artist == nil, isRadio {
            for separator in [" - ", " – ", " — ", " / "] {
                let parts = title.components(separatedBy: separator)
                guard parts.count == 2, let a = clean(parts[0]), let t = clean(parts[1]) else { continue }
                artist = a
                title = t
                break
            }
        }
        guard let artist else { return nil }
        for value in [artist, title] {
            let lower = value.lowercased()
            if let station, lower == station { return nil }
            if lower.contains("http://") || lower.contains("https://") || lower.hasPrefix("www.") { return nil }
        }
        if artist.lowercased() == title.lowercased() { return nil }
        let duration = player.isLive ? nil : player.durationMs.map { $0 / 1000 }.flatMap { $0 > 0 ? $0 : nil }
        let context = player.station?.id ?? player.serviceID ?? source?.rawValue ?? ""
        return ScrobbleTrack(artist: artist, title: title, album: clean(player.album), duration: duration, context: context)
    }
}

/// Règles Last.fm appliquées au temps réellement écouté.
///
/// - Morceau de durée connue : envoyé seulement s'il dure plus de 30 s, dès qu'il a été écouté
///   la moitié de sa durée ou 4 minutes (le premier des deux).
/// - Flux sans durée (radio) : envoyé après 4 minutes d'écoute du même titre, ou quand le
///   titre change sur le même flux (morceau suivant) après au moins 30 s d'écoute. Changer
///   de station, arrêter ou passer sur une autre source n'envoie rien en dessous de 4 minutes.
/// - Seul compte le temps de lecture observé : pauses, arrêts et métadonnées absentes ne
///   comptent pas ; un écart entre deux observations est plafonné (`maxTickGap`, veille du Mac).
/// - « En cours de lecture » (updateNowPlaying) au début de la lecture d'un nouveau morceau.
/// - Un morceau n'est envoyé qu'une fois tant qu'il reste le morceau en cours (pas de doublon) ;
///   le timestamp est le début de sa lecture.
/// - Un morceau interrompu plus de `resumeWindow` est oublié.
public struct ScrobbleTracker: Sendable {
    public enum Action: Equatable, Sendable {
        case nowPlaying(ScrobbleEntry)
        case scrobble(ScrobbleEntry)
    }

    public static let minimumDuration = 30
    public static let maximumThreshold: TimeInterval = 240
    public static let streamMinimum: TimeInterval = 30

    public var maxTickGap: TimeInterval
    public var resumeWindow: TimeInterval

    struct Current: Sendable {
        var track: ScrobbleTrack
        var startedAt: Date?
        var played: TimeInterval = 0
        /// Dernière observation en lecture (`nil` = pas en lecture à la dernière observation).
        var lastTick: Date?
        /// Dernier instant de lecture connu (oubli après `resumeWindow`).
        var lastPlayed: Date
        var announced = false
        var scrobbled = false
    }

    private(set) var current: Current?

    public init(maxTickGap: TimeInterval = 60, resumeWindow: TimeInterval = 30 * 60) {
        self.maxTickGap = maxTickGap
        self.resumeWindow = resumeWindow
    }

    /// Temps écouté du morceau en cours (secondes).
    public var playedSeconds: TimeInterval { current?.played ?? 0 }

    /// Seuil d'envoi d'un morceau de durée connue ; `nil` s'il est trop court.
    public static func threshold(duration: Int) -> TimeInterval? {
        guard duration > minimumDuration else { return nil }
        return min(TimeInterval(duration) / 2, maximumThreshold)
    }

    /// Nouvelle observation : `track` = morceau fiable de la catégorie autorisée (ou `nil`),
    /// `isPlaying` = lecture en cours. Renvoie ce qu'il faut envoyer à Last.fm.
    public mutating func observe(_ track: ScrobbleTrack?, isPlaying: Bool, at now: Date) -> [Action] {
        var actions: [Action] = []
        if var cur = current {
            if let last = cur.lastTick {
                // Fait avancer le compteur jusqu'à maintenant (écart plafonné).
                cur.played += min(max(0, now.timeIntervalSince(last)), maxTickGap)
                cur.lastPlayed = now
                cur.lastTick = nil
            } else if now.timeIntervalSince(cur.lastPlayed) > resumeWindow {
                // Interrompu trop longtemps : oublié.
                cur.played = 0
                cur.startedAt = nil
                cur.lastPlayed = now
                if !cur.scrobbled { cur.announced = false }
            }
            current = cur
        }

        if let cur = current, let track, track.identity != cur.track.identity {
            // Morceau suivant sur le même flux : envoyé s'il a été écouté au moins 30 s.
            if !cur.scrobbled, cur.track.isStream, cur.track.context == track.context,
               cur.played >= Self.streamMinimum, let start = cur.startedAt {
                actions.append(.scrobble(cur.track.entry(timestamp: Self.timestamp(start))))
            }
            current = nil
        }

        // Rien de fiable : le morceau en cours est suspendu (pas de comptage).
        guard let track else { return actions + evaluate() }

        var cur = current ?? Current(track: track, lastPlayed: now)
        if cur.track.album == nil { cur.track.album = track.album }
        if cur.track.duration == nil, cur.played == 0 { cur.track.duration = track.duration }
        if isPlaying {
            if cur.startedAt == nil { cur.startedAt = now }
            cur.lastTick = now
            cur.lastPlayed = now
            if !cur.announced, let start = cur.startedAt {
                cur.announced = true
                actions.append(.nowPlaying(cur.track.entry(timestamp: Self.timestamp(start))))
            }
        }
        current = cur
        return actions + evaluate()
    }

    /// Envoi dès que le seuil est atteint (durée connue ou 4 minutes de flux).
    private mutating func evaluate() -> [Action] {
        guard var cur = current, !cur.scrobbled, let start = cur.startedAt else { return [] }
        let threshold: TimeInterval
        if let duration = cur.track.duration {
            guard let t = Self.threshold(duration: duration) else { return [] }
            threshold = t
        } else {
            threshold = Self.maximumThreshold
        }
        guard cur.played >= threshold else { return [] }
        cur.scrobbled = true
        current = cur
        return [.scrobble(cur.track.entry(timestamp: Self.timestamp(start)))]
    }

    static func timestamp(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }
}
