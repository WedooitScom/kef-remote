import CryptoKit
import Foundation
import Testing
@testable import KEFKit

// Last.fm : signature, requêtes, réponses, règles de scrobbling, file hors ligne.
// Aucun appel réseau : transport factice, identifiants factices évidents.

private let fakeCredentials = LastFMCredentials(apiKey: "test-key", apiSecret: "test-secret")

/// Transport factice : rejoue des réponses et garde les requêtes (corps décodé).
final class FakeLastFMTransport: LastFMTransport, @unchecked Sendable {
    typealias Handler = @Sendable (_ method: String, _ params: [String: String]) throws -> (Int, String)
    private let lock = NSLock()
    private var handler: Handler
    private var calls: [[String: String]] = []

    init(_ handler: @escaping Handler) { self.handler = handler }

    func respond(_ handler: @escaping Handler) { lock.withLock { self.handler = handler } }
    var requests: [[String: String]] { lock.withLock { calls } }
    func requests(_ method: String) -> [[String: String]] { requests.filter { $0["method"] == method } }

    static func decodeForm(_ data: Data?) -> [String: String] {
        var result: [String: String] = [:]
        for pair in String(decoding: data ?? Data(), as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            result[parts[0].removingPercentEncoding ?? parts[0]] = parts[1].removingPercentEncoding ?? parts[1]
        }
        return result
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let params = Self.decodeForm(request.httpBody)
        let handler = lock.withLock { () -> Handler in
            calls.append(params)
            return handler
        }
        let (status, body) = try handler(params["method"] ?? "", params)
        return (Data(body.utf8), status)
    }
}

@Suite("Last.fm : API")
struct LastFMAPITests {
    /// MD5 hexadécimal d'une chaîne écrite à la main (référence ; aucune empreinte en dur dans le dépôt).
    static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func signatureMatchesTheReferenceAlgorithm() {
        let params = ["method": "auth.getToken", "api_key": "test-key", "format": "json"]
        let sig = LastFMSignature.sign(params, secret: "test-secret")
        #expect(sig == Self.md5("api_keytest-keymethodauth.getTokentest-secret"))
        #expect(sig.count == 32 && sig.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        // `format` (et `callback`) ne sont pas signés.
        #expect(LastFMSignature.sign(params.filter { $0.key != "format" }, secret: "test-secret") == sig)
        #expect(LastFMSignature.sign(params.merging(["callback": "x"]) { a, _ in a }, secret: "test-secret") == sig)
        // Le secret compte.
        #expect(LastFMSignature.sign(params, secret: "other-test-secret") != sig)
    }

    @Test func signatureSortsParametersAndHandlesUnicode() {
        let params = ["track[0]": "Title = 1/2", "artist[0]": "Ünïcode Artist", "album[0]": "Albüm & Co",
                      "timestamp[0]": "1700000000", "method": "track.scrobble", "api_key": "test-key",
                      "sk": "test-session-key"]
        let payload = "album[0]Albüm & Coapi_keytest-keyartist[0]Ünïcode Artistmethodtrack.scrobble"
            + "sktest-session-keytimestamp[0]1700000000track[0]Title = 1/2test-secret"
        #expect(LastFMSignature.sign(params, secret: "test-secret") == Self.md5(payload))
    }

    @Test func requestIsASignedHTTPSPostInJSON() throws {
        let client = LastFMClient(credentials: fakeCredentials, transport: FakeLastFMTransport { _, _ in (200, "{}") })
        let entry = ScrobbleEntry(artist: "Artist & Co", track: "Song + More", album: "Album", duration: 200, timestamp: 1_700_000_000)
        let request = client.request(method: "track.scrobble", parameters: LastFMClient.scrobbleParameters([entry]),
                                     sessionKey: "test-session-key")
        #expect(request.url?.absoluteString == "https://ws.audioscrobbler.com/2.0/")
        #expect(request.httpMethod == "POST")
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("artist%5B0%5D=Artist%20%26%20Co"))
        #expect(body.contains("track%5B0%5D=Song%20%2B%20More"))
        let params = FakeLastFMTransport.decodeForm(request.httpBody)
        #expect(params["format"] == "json")
        #expect(params["sk"] == "test-session-key")
        #expect(params["api_key"] == "test-key")
        #expect(params["duration[0]"] == "200")
        #expect(params["timestamp[0]"] == "1700000000")
        var unsigned = params
        let sig = try #require(params["api_sig"])
        unsigned["api_sig"] = nil
        #expect(LastFMSignature.sign(unsigned, secret: "test-secret") == sig)
    }

    @Test func authorizationURL() {
        let client = LastFMClient(credentials: fakeCredentials, transport: FakeLastFMTransport { _, _ in (200, "{}") })
        #expect(client.authorizationURL(token: "test-token").absoluteString
                == "https://www.last.fm/api/auth/?api_key=test-key&token=test-token")
    }

    @Test func parsesTokenSessionAndScrobbleResponses() async throws {
        let transport = FakeLastFMTransport { method, _ in
            switch method {
            case "auth.getToken": (200, #"{"token":"test-token"}"#)
            case "auth.getSession": (200, #"{"session":{"name":"test-user","key":"test-session-key","subscriber":0}}"#)
            case "track.scrobble": (200, #"{"scrobbles":{"@attr":{"accepted":"2","ignored":1},"scrobble":[]}}"#)
            default: (200, #"{"nowplaying":{}}"#)
            }
        }
        let client = LastFMClient(credentials: fakeCredentials, transport: transport)
        #expect(try await client.getToken() == "test-token")
        #expect(try await client.getSession(token: "test-token") == LastFMSession(username: "test-user", key: "test-session-key"))
        let entries = (0..<3).map { ScrobbleEntry(artist: "A", track: "T\($0)", timestamp: 1_700_000_000 + $0) }
        let result = try await client.scrobble(entries, sessionKey: "test-session-key")
        #expect(result == .init(accepted: 2, ignored: 1))
        try await client.updateNowPlaying(entries[0], sessionKey: "test-session-key")
        #expect(transport.requests.map { $0["method"] } == ["auth.getToken", "auth.getSession", "track.scrobble", "track.updateNowPlaying"])
        #expect(transport.requests[1]["token"] == "test-token")
    }

    @Test func parsesErrors() {
        #expect(throws: LastFMError.api(code: 9, message: "Invalid session key")) {
            try LastFMClient.parse(Data(#"{"error":9,"message":"Invalid session key"}"#.utf8), status: 403)
        }
        #expect(throws: LastFMError.http(503)) { try LastFMClient.parse(Data("Service Unavailable".utf8), status: 503) }
        #expect(throws: LastFMError.invalidResponse) { try LastFMClient.parse(Data("[]".utf8), status: 200) }
        #expect(throws: LastFMError.invalidResponse) {
            try LastFMClient.parseScrobbleResult(["nowplaying": [:]], sent: 1)
        }
    }

    @Test func errorDispositions() {
        #expect(LastFMError.api(code: 9, message: "").disposition == .reauthenticate)
        #expect(LastFMError.api(code: 14, message: "").disposition == .reauthenticate)
        #expect(LastFMError.api(code: 11, message: "").disposition == .retryLater)
        #expect(LastFMError.api(code: 16, message: "").disposition == .retryLater)
        #expect(LastFMError.api(code: 29, message: "").disposition == .retryLater)
        #expect(LastFMError.api(code: 10, message: "").disposition == .fixCredentials)
        #expect(LastFMError.api(code: 13, message: "").disposition == .fixCredentials)
        #expect(LastFMError.api(code: 6, message: "").disposition == .drop)
        #expect(LastFMError.network("hors ligne").disposition == .retryLater)
        #expect(LastFMError.http(500).disposition == .retryLater)
        #expect(LastFMError.http(400).disposition == .drop)
    }

    @Test func missingCredentialsNeverHitTheNetwork() async {
        let transport = FakeLastFMTransport { _, _ in (200, "{}") }
        let client = LastFMClient(credentials: LastFMCredentials(apiKey: "test-key", apiSecret: " "), transport: transport)
        await #expect(throws: LastFMError.missingCredentials) { try await client.getToken() }
        #expect(transport.requests.isEmpty)
    }
}

// MARK: - Règles

@Suite("Last.fm : règles de scrobbling")
struct ScrobbleRulesTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let song = ScrobbleTrack(artist: "Artist", title: "Song", album: "Album", duration: 200, context: "spotify")

    /// Lecture continue de `seconds` secondes par pas de 5 s ; renvoie les actions et l'instant final.
    func play(_ tracker: inout ScrobbleTracker, _ track: ScrobbleTrack?, from start: Date, seconds: Int,
              playing: Bool = true) -> ([ScrobbleTracker.Action], Date) {
        var actions: [ScrobbleTracker.Action] = []
        var t = start
        actions += tracker.observe(track, isPlaying: playing, at: t)
        for _ in 0..<(seconds / 5) {
            t += 5
            actions += tracker.observe(track, isPlaying: playing, at: t)
        }
        return (actions, t)
    }

    func scrobbles(_ actions: [ScrobbleTracker.Action]) -> [ScrobbleEntry] {
        actions.compactMap { if case .scrobble(let e) = $0 { e } else { nil } }
    }

    func nowPlayings(_ actions: [ScrobbleTracker.Action]) -> [ScrobbleEntry] {
        actions.compactMap { if case .nowPlaying(let e) = $0 { e } else { nil } }
    }

    @Test func thresholds() {
        #expect(ScrobbleTracker.threshold(duration: 30) == nil)
        #expect(ScrobbleTracker.threshold(duration: 31) == 15.5)
        #expect(ScrobbleTracker.threshold(duration: 200) == 100)
        #expect(ScrobbleTracker.threshold(duration: 480) == 240)
        #expect(ScrobbleTracker.threshold(duration: 3600) == 240)
    }

    @Test func nowPlayingAtStartThenScrobbleAtHalf() {
        var tracker = ScrobbleTracker()
        let (first, t1) = play(&tracker, song, from: t0, seconds: 95)
        #expect(nowPlayings(first).count == 1)
        #expect(nowPlayings(first).first?.timestamp == 1_700_000_000)
        #expect(scrobbles(first).isEmpty)
        let (second, _) = play(&tracker, song, from: t1 + 5, seconds: 60)
        let sent = scrobbles(second)
        #expect(sent.count == 1)
        #expect(sent.first == ScrobbleEntry(artist: "Artist", track: "Song", album: "Album", duration: 200, timestamp: 1_700_000_000))
        #expect(nowPlayings(second).isEmpty)
    }

    @Test func longTrackScrobblesAfterFourMinutes() {
        var tracker = ScrobbleTracker()
        let long = ScrobbleTrack(artist: "Artist", title: "Epic", duration: 1200, context: "upnp")
        let (a, t) = play(&tracker, long, from: t0, seconds: 235)
        #expect(scrobbles(a).isEmpty)
        let (b, _) = play(&tracker, long, from: t + 5, seconds: 0)
        #expect(scrobbles(b).count == 1)
    }

    @Test func shortTracksAreNeverScrobbled() {
        var tracker = ScrobbleTracker()
        let jingle = ScrobbleTrack(artist: "Artist", title: "Jingle", duration: 30, context: "upnp")
        let (actions, _) = play(&tracker, jingle, from: t0, seconds: 30)
        #expect(nowPlayings(actions).count == 1)
        #expect(scrobbles(actions).isEmpty)
    }

    @Test func pausesAreNotCounted() {
        var tracker = ScrobbleTracker()
        var (actions, t) = play(&tracker, song, from: t0, seconds: 60)
        // Dix minutes de pause : rien ne s'accumule.
        let paused = play(&tracker, song, from: t + 5, seconds: 600, playing: false)
        actions += paused.0
        t = paused.1
        #expect(scrobbles(actions).isEmpty)
        #expect(tracker.playedSeconds == 65)
        // Reprise : 35 s de plus suffisent (65 + 35 = 100 = moitié de 200 s).
        let resumed = play(&tracker, song, from: t + 5, seconds: 35)
        #expect(scrobbles(resumed.0).count == 1)
        #expect(scrobbles(resumed.0).first?.timestamp == 1_700_000_000)
        #expect(nowPlayings(resumed.0).isEmpty)
    }

    @Test func noDuplicateForTheSameTrack() {
        var tracker = ScrobbleTracker()
        let (actions, t) = play(&tracker, song, from: t0, seconds: 200)
        #expect(scrobbles(actions).count == 1)
        // Le même morceau continue (ou revient après une coupure de métadonnées).
        let more = play(&tracker, song, from: t + 5, seconds: 300)
        let gap = tracker.observe(nil, isPlaying: true, at: more.1 + 5)
        let back = play(&tracker, song, from: more.1 + 10, seconds: 100)
        #expect(scrobbles(more.0 + gap + back.0).isEmpty)
    }

    @Test func gapsBetweenObservationsAreCapped() {
        var tracker = ScrobbleTracker(maxTickGap: 60)
        _ = tracker.observe(song, isPlaying: true, at: t0)
        // Veille du Mac : 2 heures sans observation ne comptent que pour 60 s.
        let actions = tracker.observe(song, isPlaying: true, at: t0 + 7200)
        #expect(scrobbles(actions).isEmpty)
        #expect(tracker.playedSeconds == 60)
    }

    @Test func radioScrobblesAfterFourMinutesOfTheSameTitle() {
        var tracker = ScrobbleTracker()
        let radio = ScrobbleTrack(artist: "Artist", title: "Live Song", context: "station-1")
        let (a, t) = play(&tracker, radio, from: t0, seconds: 235)
        #expect(nowPlayings(a).count == 1)
        #expect(scrobbles(a).isEmpty)
        let (b, _) = play(&tracker, radio, from: t + 5, seconds: 60)
        #expect(scrobbles(b).count == 1)
        #expect(scrobbles(b).first?.duration == nil)
    }

    @Test func radioScrobblesOnTitleChangeAfterThirtySeconds() {
        var tracker = ScrobbleTracker()
        let first = ScrobbleTrack(artist: "Artist", title: "First", context: "station-1")
        let second = ScrobbleTrack(artist: "Other", title: "Second", context: "station-1")
        let (_, t) = play(&tracker, first, from: t0, seconds: 40)
        let change = tracker.observe(second, isPlaying: true, at: t + 5)
        #expect(scrobbles(change).map(\.track) == ["First"])
        #expect(scrobbles(change).first?.timestamp == 1_700_000_000)
        #expect(nowPlayings(change).map(\.track) == ["Second"])
        // Le second titre ne dure que 20 s avant le suivant : rien.
        let (_, t2) = play(&tracker, second, from: t + 5, seconds: 20)
        let third = tracker.observe(ScrobbleTrack(artist: "X", title: "Third", context: "station-1"), isPlaying: true, at: t2 + 5)
        #expect(scrobbles(third).isEmpty)
    }

    @Test func switchingStationOrStoppingDoesNotScrobbleARadioTitle() {
        var tracker = ScrobbleTracker()
        let a = ScrobbleTrack(artist: "Artist", title: "First", context: "station-1")
        let b = ScrobbleTrack(artist: "Artist", title: "Other", context: "station-2")
        let (_, t) = play(&tracker, a, from: t0, seconds: 120)
        #expect(scrobbles(tracker.observe(b, isPlaying: true, at: t + 5)).isEmpty)
        var other = ScrobbleTracker()
        let (_, t2) = play(&other, a, from: t0, seconds: 120)
        let stop = play(&other, nil, from: t2 + 5, seconds: 600, playing: false)
        #expect(scrobbles(stop.0).isEmpty)
    }

    @Test func nothingUntilPlaybackStarts() {
        var tracker = ScrobbleTracker()
        let (paused, t) = play(&tracker, song, from: t0, seconds: 300, playing: false)
        #expect(paused.isEmpty)
        let started = tracker.observe(song, isPlaying: true, at: t + 5)
        #expect(nowPlayings(started).first?.timestamp == Int((t + 5).timeIntervalSince1970))
    }

    @Test func longInterruptionForgetsTheTrack() {
        var tracker = ScrobbleTracker(resumeWindow: 1800)
        let (_, t) = play(&tracker, song, from: t0, seconds: 90)
        _ = tracker.observe(song, isPlaying: false, at: t + 5)
        let resumed = tracker.observe(song, isPlaying: true, at: t + 3600)
        #expect(nowPlayings(resumed).first?.timestamp == Int((t + 3600).timeIntervalSince1970))
        #expect(tracker.playedSeconds == 0)
    }
}

// MARK: - Métadonnées et sources

@Suite("Last.fm : métadonnées")
struct ScrobbleMetadataTests {
    let station = Station(id: "s1", title: "FIP", path: "airable:fip")

    func radio(title: String?, artist: String?) -> PlayerInfo {
        PlayerInfo(state: .playing, title: title, artist: artist, serviceID: KEFParser.airableService,
                   isLive: true, station: station, canSkip: false)
    }

    @Test func reliableTrack() {
        let player = PlayerInfo(state: .playing, title: " Song ", artist: "Artist", album: "Album",
                                serviceID: "spotify", durationMs: 215_000)
        let track = ScrobbleTrack.from(player: player, source: .wifi)
        #expect(track == ScrobbleTrack(artist: "Artist", title: "Song", album: "Album", duration: 215, context: "spotify"))
    }

    @Test func radioWithoutReliableMetadataSendsNothing() {
        #expect(ScrobbleTrack.from(player: radio(title: "FIP", artist: nil), source: .wifi) == nil)
        #expect(ScrobbleTrack.from(player: radio(title: "Song", artist: "FIP"), source: .wifi) == nil)
        #expect(ScrobbleTrack.from(player: radio(title: "fip", artist: "Someone"), source: .wifi) == nil)
        #expect(ScrobbleTrack.from(player: radio(title: "Song", artist: nil), source: .wifi) == nil)
        #expect(ScrobbleTrack.from(player: radio(title: "https://fip.fr", artist: "Artist"), source: .wifi) == nil)
        #expect(ScrobbleTrack.from(player: radio(title: "Song", artist: "Unknown"), source: .wifi) == nil)
        #expect(ScrobbleTrack.from(player: radio(title: "  ", artist: "Artist"), source: .wifi) == nil)
    }

    @Test func radioTitleIsSplitWhenThereIsNoArtist() {
        let track = ScrobbleTrack.from(player: radio(title: "Miles Davis - So What", artist: nil), source: .wifi)
        #expect(track?.artist == "Miles Davis")
        #expect(track?.title == "So What")
        #expect(track?.isStream == true)
        #expect(track?.context == "s1")
        // Le nom de la station dans l'artiste est ignoré, le titre découpé prend le relais.
        let other = ScrobbleTrack.from(player: radio(title: "Nina Simone - Feeling Good", artist: "FIP"), source: .wifi)
        #expect(other?.artist == "Nina Simone")
    }

    @Test func categories() {
        let radioPlayer = radio(title: "x", artist: "y")
        #expect(ScrobbleCategory.of(source: .wifi, player: radioPlayer) == .radio)
        #expect(ScrobbleCategory.of(source: .wifi, player: PlayerInfo(serviceID: "spotifyConnect")) == .connect)
        #expect(ScrobbleCategory.of(source: .wifi, player: PlayerInfo(serviceID: "TidalConnect")) == .connect)
        #expect(ScrobbleCategory.of(source: .wifi, player: PlayerInfo(serviceID: "airplay")) == .streaming)
        #expect(ScrobbleCategory.of(source: nil, player: PlayerInfo(serviceID: "UPnP")) == .streaming)
        #expect(ScrobbleCategory.of(source: .bluetooth, player: radioPlayer) == .bluetooth)
        #expect(ScrobbleCategory.of(source: .optic, player: PlayerInfo()) == .optic)
        #expect(ScrobbleCategory.defaultEnabled == [.radio, .connect, .streaming])
    }
}

// MARK: - File et envoi

@Suite("Last.fm : file d'attente et envoi")
@MainActor
struct LastFMScrobblerTests {
    static let base = 1_700_000_000

    static func entries(_ count: Int, from start: Int = base) -> [ScrobbleEntry] {
        (0..<count).map { ScrobbleEntry(artist: "Artist \($0)", track: "Track \($0)", timestamp: start + $0 * 60) }
    }

    static func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("kef-lastfm-\(UUID().uuidString).json")
    }

    func makeScrobbler(_ transport: FakeLastFMTransport, connected: Bool = true, queueURL: URL? = nil,
                       networkAllowed: Bool = true, now: Date = Date(timeIntervalSince1970: TimeInterval(LastFMScrobblerTests.base + 3600))) -> LastFMScrobbler {
        var values: [LastFMSecret: String] = [.apiKey: "test-key", .apiSecret: "test-secret"]
        if connected {
            values[.sessionKey] = "test-session-key"
            values[.username] = "test-user"
        }
        let scrobbler = LastFMScrobbler(secrets: InMemorySecretStore(values), transport: transport, queueURL: queueURL,
                                        defaults: nil, environment: [:], networkAllowed: networkAllowed, now: { now })
        scrobbler.retryDelays = (.seconds(3600), .seconds(7200))  // pas de nouvel essai pendant le test
        return scrobbler
    }

    nonisolated static func accepted(_ params: [String: String]) -> (Int, String) {
        let n = params.keys.filter { $0.hasPrefix("artist[") }.count
        return (200, #"{"scrobbles":{"@attr":{"accepted":\#(n),"ignored":0}}}"#)
    }

    @Test func queueIsPersistedAndPruned() throws {
        let url = Self.tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var queue = ScrobbleQueue(fileURL: url)
        for entry in Self.entries(3) { queue.append(entry) }
        queue.append(Self.entries(1)[0])  // doublon ignoré
        #expect(ScrobbleQueue(fileURL: url).items == Self.entries(3))
        queue.remove([Self.entries(3)[1]])
        #expect(ScrobbleQueue(fileURL: url).count == 2)
        // Plus de 14 jours : abandonnés.
        let removed = queue.prune(now: Date(timeIntervalSince1970: TimeInterval(Self.base + 61) + ScrobbleQueue.maxAge))
        #expect(removed == 1)
        #expect(ScrobbleQueue(fileURL: url).items.map(\.track) == ["Track 2"])
        // Rien de secret dans le fichier.
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("test-key") && !text.contains("test-secret") && !text.contains("session"))
    }

    @Test func flushSendsBatchesOfFifty() async {
        let transport = FakeLastFMTransport { _, params in Self.accepted(params) }
        let scrobbler = makeScrobbler(transport, networkAllowed: false)  // mise en file sans envoi immédiat
        for entry in Self.entries(120) { scrobbler.enqueue(entry) }
        #expect(scrobbler.pendingCount == 120)
        #expect(transport.requests.isEmpty)

        let sender = makeScrobbler(transport)
        for entry in scrobbler.pending { sender.enqueueWithoutFlush(entry) }
        await sender.flush()
        let batches = transport.requests("track.scrobble")
        #expect(batches.map { $0.keys.filter { $0.hasPrefix("artist[") }.count } == [50, 50, 20])
        #expect(batches[0]["artist[0]"] == "Artist 0")
        #expect(batches[2]["track[19]"] == "Track 119")
        #expect(batches.allSatisfy { $0["sk"] == "test-session-key" })
        #expect(sender.pendingCount == 0)
        #expect(sender.lastScrobble?.track == "Track 119")
        #expect(sender.lastError == nil)
    }

    @Test func networkFailureKeepsTheQueueAndSchedulesARetry() async {
        let transport = FakeLastFMTransport { _, _ in throw URLError(.notConnectedToInternet) }
        let scrobbler = makeScrobbler(transport)
        for entry in Self.entries(3) { scrobbler.enqueueWithoutFlush(entry) }
        await scrobbler.flush()
        #expect(scrobbler.pendingCount == 3)
        #expect(scrobbler.lastError != nil)
        #expect(scrobbler.nextRetryDelay == .seconds(3600))
        // Retour du réseau.
        transport.respond { _, params in Self.accepted(params) }
        await scrobbler.flush()
        #expect(scrobbler.pendingCount == 0)
        #expect(scrobbler.lastError == nil)
    }

    @Test func invalidSessionAsksToReconnectAndKeepsTheQueue() async {
        let transport = FakeLastFMTransport { _, _ in (403, #"{"error":9,"message":"Invalid session key - Please re-authenticate"}"#) }
        let scrobbler = makeScrobbler(transport)
        for entry in Self.entries(2) { scrobbler.enqueueWithoutFlush(entry) }
        await scrobbler.flush()
        #expect(!scrobbler.isConnected)
        #expect(scrobbler.pendingCount == 2)
        #expect(scrobbler.lastError == "Session Last.fm expirée : reconnectez-vous")
        // Plus de session : plus aucun envoi.
        await scrobbler.flush()
        #expect(transport.requests.count == 1)
    }

    @Test func definitiveErrorDropsTheBatch() async {
        let transport = FakeLastFMTransport { _, _ in (400, #"{"error":6,"message":"Invalid parameters"}"#) }
        let scrobbler = makeScrobbler(transport)
        for entry in Self.entries(60) { scrobbler.enqueueWithoutFlush(entry) }
        await scrobbler.flush()
        #expect(scrobbler.pendingCount == 0)
        #expect(transport.requests.count == 2)
        #expect(scrobbler.lastError == "Erreur Last.fm 6 : Invalid parameters")
    }

    @Test func observingPlaybackSendsNowPlayingThenScrobbles() async throws {
        let transport = FakeLastFMTransport { method, params in
            method == "track.scrobble" ? Self.accepted(params) : (200, #"{"nowplaying":{}}"#)
        }
        let scrobbler = makeScrobbler(transport)
        let start = Date(timeIntervalSince1970: TimeInterval(Self.base + 3000))
        var snapshot = SpeakerSnapshot(power: .on, source: .wifi)
        snapshot.player = PlayerInfo(state: .playing, title: "Song", artist: "Artist", album: "Album",
                                     serviceID: "airplay", durationMs: 180_000)
        for i in 0...20 { scrobbler.observe(snapshot, isOnline: true, at: start + TimeInterval(i * 5)) }
        try await waitForLastFM { transport.requests("track.scrobble").count == 1 && !scrobbler.isFlushing }
        let nowPlaying = try #require(transport.requests("track.updateNowPlaying").first)
        #expect(nowPlaying["artist"] == "Artist" && nowPlaying["track"] == "Song" && nowPlaying["duration"] == "180")
        let scrobble = try #require(transport.requests("track.scrobble").first)
        #expect(scrobble["timestamp[0]"] == String(Self.base + 3000))
        #expect(scrobble["album[0]"] == "Album")
        #expect(scrobbler.pendingCount == 0)
    }

    @Test func disabledCategoriesAndSettingsSendNothing() async throws {
        let transport = FakeLastFMTransport { _, params in Self.accepted(params) }
        let scrobbler = makeScrobbler(transport)
        let start = Date(timeIntervalSince1970: TimeInterval(Self.base))
        var tv = SpeakerSnapshot(power: .on, source: .tv)
        tv.player = PlayerInfo(state: .playing, title: "Song", artist: "Artist", durationMs: 180_000)
        for i in 0...40 { scrobbler.observe(tv, isOnline: true, at: start + TimeInterval(i * 5)) }
        scrobbler.isEnabled = false
        var wifi = tv
        wifi.source = .wifi
        for i in 0...40 { scrobbler.observe(wifi, isOnline: true, at: start + TimeInterval(300 + i * 5)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.requests.isEmpty)
        #expect(scrobbler.pendingCount == 0)
    }

    @Test func noNetworkWhenNotAllowed() async {
        let transport = FakeLastFMTransport { _, params in Self.accepted(params) }
        let scrobbler = makeScrobbler(transport, networkAllowed: false)
        #expect(await scrobbler.beginAuthorization() == nil)
        var snapshot = SpeakerSnapshot(power: .on, source: .wifi)
        snapshot.player = PlayerInfo(state: .playing, title: "Song", artist: "Artist", serviceID: "airplay", durationMs: 100_000)
        let start = Date(timeIntervalSince1970: TimeInterval(Self.base))
        for i in 0...30 { scrobbler.observe(snapshot, isOnline: true, at: start + TimeInterval(i * 5)) }
        await scrobbler.flush()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(transport.requests.isEmpty)
        #expect(scrobbler.pendingCount == 1)
    }

    @Test func desktopAuthorizationFlow() async throws {
        let transport = FakeLastFMTransport { method, _ in
            switch method {
            case "auth.getToken": (200, #"{"token":"test-token"}"#)
            default: (403, #"{"error":14,"message":"Unauthorized Token"}"#)
            }
        }
        let secrets = InMemorySecretStore([.apiKey: "test-key", .apiSecret: "test-secret"])
        let scrobbler = LastFMScrobbler(secrets: secrets, transport: transport, queueURL: nil, defaults: nil, environment: [:])
        scrobbler.authPollInterval = .milliseconds(10)
        let url = try #require(await scrobbler.beginAuthorization())
        #expect(url.absoluteString == "https://www.last.fm/api/auth/?api_key=test-key&token=test-token")
        #expect(scrobbler.authState == .awaitingAuthorization(url))
        try await waitForLastFM { transport.requests("auth.getSession").count >= 2 }
        #expect(!scrobbler.isConnected)
        #expect(scrobbler.lastError == nil)  // « pas encore autorisé » pendant le sondage : silencieux

        transport.respond { _, _ in (200, #"{"session":{"name":"test-user","key":"test-session-key","subscriber":0}}"#) }
        scrobbler.completeAuthorization()
        try await waitForLastFM { scrobbler.isConnected }
        #expect(scrobbler.username == "test-user")
        #expect(scrobbler.authState == .idle)
        #expect(secrets.value(for: .sessionKey) == "test-session-key")

        scrobbler.disconnect()
        #expect(!scrobbler.isConnected)
        #expect(secrets.value(for: .sessionKey) == nil && secrets.value(for: .username) == nil)
        #expect(secrets.value(for: .apiKey) == "test-key")
    }

    @Test func credentialsComeFromTheStoreThenTheEnvironment() {
        let transport = FakeLastFMTransport { _, _ in (200, "{}") }
        let secrets = InMemorySecretStore()
        let env = ["LASTFM_API_KEY": "env-test-key", "LASTFM_API_SECRET": "env-test-secret"]
        let scrobbler = LastFMScrobbler(secrets: secrets, transport: transport, queueURL: nil, defaults: nil, environment: env)
        #expect(scrobbler.credentials == LastFMCredentials(apiKey: "env-test-key", apiSecret: "env-test-secret"))
        #expect(scrobbler.usesEnvironmentCredentials)
        scrobbler.saveCredentials(apiKey: " test-key ", apiSecret: "test-secret")
        #expect(scrobbler.credentials == fakeCredentials)
        #expect(!scrobbler.usesEnvironmentCredentials)
        // Secret vide : l'ancien est gardé.
        scrobbler.saveCredentials(apiKey: "test-key", apiSecret: "")
        #expect(secrets.value(for: .apiSecret) == "test-secret")
        // Changer de clé invalide la session.
        try? secrets.set("test-session-key", for: .sessionKey)
        let connected = LastFMScrobbler(secrets: secrets, transport: transport, queueURL: nil, defaults: nil, environment: [:])
        #expect(connected.isConnected)
        connected.saveCredentials(apiKey: "other-test-key", apiSecret: "")
        #expect(!connected.isConnected)
        #expect(secrets.value(for: .sessionKey) == nil)
    }
}

/// Attend une condition (tâches de fond du scrobbler), au plus ~2 s.
@MainActor
func waitForLastFM(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition jamais remplie")
}
