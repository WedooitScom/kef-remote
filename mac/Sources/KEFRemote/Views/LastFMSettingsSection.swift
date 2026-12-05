import AppKit
import KEFKit
import SwiftUI

/// Réglages › Last.fm : identifiants (Trousseau), connexion, sources envoyées, état des envois.
struct LastFMSettingsSection: View {
    @Bindable var scrobbler: LastFMScrobbler
    let isDemo: Bool
    @State private var apiKey = ""
    @State private var apiSecret = ""
    @State private var showsSources = false

    static let createKeyURL = URL(string: "https://www.last.fm/api/account/create")!

    var body: some View {
        Section {
            if isDemo {
                Label("Last.fm est désactivé en mode démo : aucune écoute n'est envoyée.", systemImage: "theatermasks")
                    .foregroundStyle(.secondary)
            }
            credentialsFields
            connectionRow
            Toggle("Envoyer mes écoutes", isOn: $scrobbler.isEnabled)
                .disabled(isDemo)
            DisclosureGroup("Sources concernées", isExpanded: $showsSources) {
                ForEach(ScrobbleCategory.allCases) { category in
                    Toggle(category.label, isOn: binding(for: category))
                }
                Text("Décochez les services qui envoient déjà vos écoutes eux-mêmes (par exemple Spotify relié à Last.fm).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(isDemo)
            status
        } header: {
            Text(verbatim: "Last.fm")
        } footer: {
            Text("La clé d'API, le shared secret et la session restent dans le Trousseau de macOS. Seuls l'artiste, le titre, l'album et l'heure d'écoute sont envoyés, et uniquement quand ils sont fiables.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            apiKey = scrobbler.storedAPIKey
            apiSecret = ""
        }
    }

    // MARK: Identifiants

    @ViewBuilder private var credentialsFields: some View {
        TextField("Clé d'API", text: $apiKey, prompt: Text("Collez votre clé d'API"))
            .autocorrectionDisabled()
            .disabled(isDemo)
        SecureField("Shared secret", text: $apiSecret,
                    prompt: scrobbler.hasStoredSecret ? Text("Enregistré dans le Trousseau") : Text("Collez votre shared secret"))
            .disabled(isDemo)
        HStack {
            Link("Créer une clé d'API Last.fm…", destination: Self.createKeyURL)
            Spacer()
            Button("Enregistrer") {
                scrobbler.saveCredentials(apiKey: apiKey, apiSecret: apiSecret)
                apiKey = scrobbler.storedAPIKey
                apiSecret = ""
            }
            .disabled(isDemo || (apiKey == scrobbler.storedAPIKey && apiSecret.isEmpty))
        }
        if scrobbler.usesEnvironmentCredentials {
            Label("Identifiants lus dans LASTFM_API_KEY / LASTFM_API_SECRET (développement).", systemImage: "terminal")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Connexion

    @ViewBuilder private var connectionRow: some View {
        if let username = scrobbler.username {
            LabeledContent("Compte") {
                HStack {
                    Text(verbatim: username.isEmpty ? "Last.fm" : username)
                    Button("Se déconnecter") { scrobbler.disconnect() }
                }
            }
        } else {
            switch scrobbler.authState {
            case .idle:
                HStack {
                    Text("Non connecté").foregroundStyle(.secondary)
                    Spacer()
                    Button("Se connecter à Last.fm") {
                        Task {
                            if let url = await scrobbler.beginAuthorization() { NSWorkspace.shared.open(url) }
                        }
                    }
                    .disabled(isDemo || scrobbler.credentials == nil)
                }
            case .requestingToken:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Connexion à Last.fm…").foregroundStyle(.secondary)
                }
            case .awaitingAuthorization(let url):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Autorisez KEF Remote sur la page Last.fm ouverte dans votre navigateur.")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("J'ai autorisé") { scrobbler.completeAuthorization() }
                            .keyboardShortcut(.defaultAction)
                        Button("Rouvrir la page") { NSWorkspace.shared.open(url) }
                        Spacer()
                        Button("Annuler") { scrobbler.cancelAuthorization() }
                    }
                }
            }
        }
    }

    // MARK: État

    @ViewBuilder private var status: some View {
        if let entry = scrobbler.lastScrobble {
            LabeledContent("Dernière écoute envoyée") {
                VStack(alignment: .trailing) {
                    Text(verbatim: "\(entry.artist) — \(entry.track)").lineLimit(1).truncationMode(.middle)
                    if let date = scrobbler.lastScrobbleDate {
                        Text(date, style: .relative).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if scrobbler.pendingCount > 0 {
            LabeledContent("En attente d'envoi") {
                HStack(spacing: 6) {
                    if scrobbler.isFlushing { ProgressView().controlSize(.small) }
                    Text(verbatim: "\(scrobbler.pendingCount)")
                }
            }
        }
        if let error = scrobbler.lastError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    private func binding(for category: ScrobbleCategory) -> Binding<Bool> {
        Binding {
            scrobbler.enabledCategories.contains(category)
        } set: { on in
            if on { scrobbler.enabledCategories.insert(category) } else { scrobbler.enabledCategories.remove(category) }
        }
    }
}
