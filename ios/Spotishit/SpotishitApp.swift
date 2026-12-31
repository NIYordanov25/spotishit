import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

struct Track: Identifiable, Codable, Equatable {
    var id = UUID()
    var file: String
    var title: String
    var artist: String = "Unknown artist"
    var favorite = false
    var stream: URL?
}

@MainActor
final class PlayerStore: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var currentID: UUID?
    @Published private(set) var playing = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var errorMessage: String?
    private var player: AVAudioPlayer?
    private var radio: AVPlayer?
    private var radioStatus: NSKeyValueObservation?

    func tune(_ station: Station) {
        guard let url = URL(string: station.url_resolved), url.scheme == "https" else { return }
        if let existing = tracks.first(where: { $0.stream == url }) {
            play(existing.id, in: [existing])
            return
        }
        let track = Track(file: "", title: station.name, artist: station.country, stream: url)
        tracks.append(track)
        save()
        play(track.id, in: [track])
    }
    private func stopRadio() {
        radioStatus = nil
        radio?.pause()
        radio = nil
    }
    private var timer: Timer?
    private var queue: [UUID] = []
    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Music", isDirectory: true)
    private var database: URL { folder.appendingPathComponent("library.json") }
    var current: Track? { tracks.first { $0.id == currentID } }

    override init() {
        super.init()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: database.path) {
                tracks = try JSONDecoder().decode([Track].self, from: Data(contentsOf: database))
            }
        } catch { errorMessage = error.localizedDescription }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { errorMessage = error.localizedDescription }
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }; return .success
        }
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }; return .success
        }
        commands.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.step(1) }; return .success
        }
        commands.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.step(-1) }; return .success
        }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(event.positionTime) }; return .success
        }
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    @objc private func interrupted(_ note: Notification) {
        if let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
           value == AVAudioSession.InterruptionType.began.rawValue { pause() }
    }
    private func save() {
        do { try JSONEncoder().encode(tracks).write(to: database, options: .atomic) }
        catch { errorMessage = error.localizedDescription }
    }
    func importFiles(_ urls: [URL]) async {
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let id = UUID()
                let name = id.uuidString + "." + url.pathExtension
                let destination = folder.appendingPathComponent(name)
                try FileManager.default.copyItem(at: url, to: destination)
                var track = Track(id: id, file: name, title: url.deletingPathExtension().lastPathComponent)
                let metadata = try? await AVURLAsset(url: destination).load(.commonMetadata)
                if let metadata {
                    for item in metadata {
                        guard let value = try? await item.load(.stringValue), !value.isEmpty else { continue }
                        if item.commonKey == .commonKeyTitle { track.title = value }
                        if item.commonKey == .commonKeyArtist { track.artist = value }
                    }
                }
                tracks.append(track)
                save()
            } catch { errorMessage = "Could not import \(url.lastPathComponent): \(error.localizedDescription)" }
        }
    }
    func toggleFavorite(_ id: UUID) {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        tracks[index].favorite.toggle(); save()
    }
    func remove(_ ids: [UUID]) {
        for id in ids {
            guard let track = tracks.first(where: { $0.id == id }) else { continue }
            if currentID == id { stopRadio(); player?.stop(); player = nil; currentID = nil; playing = false; elapsed = 0; duration = 0; MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
            if track.stream == nil { try? FileManager.default.removeItem(at: folder.appendingPathComponent(track.file)) }
            tracks.removeAll { $0.id == id }; queue.removeAll { $0 == id }
        }
        save()
    }
    func play(_ id: UUID, in list: [Track]) {
        queue = list.map(\.id)
        start(id)
    }
    private func start(_ id: UUID) {
        guard let track = tracks.first(where: { $0.id == id }) else { return }
        do {
            if let url = track.stream {
                try AVAudioSession.sharedInstance().setActive(true)
                stopRadio()
                player?.stop()
                player = nil
                let item = AVPlayerItem(url: url)
                let live = AVPlayer(playerItem: item)
                radio = live
                currentID = id
                duration = 0
                elapsed = 0
                playing = true
                radioStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    Task { @MainActor in
                        guard let self, self.radio?.currentItem === item else { return }
                        self.pause()
                        self.errorMessage = item.error?.localizedDescription ?? "Station unavailable"
                        self.stopRadio()
                    }
                }
                live.play()
                updateNowPlaying()
                return
            }
            let next = try AVAudioPlayer(contentsOf: folder.appendingPathComponent(track.file))
            next.delegate = self; next.prepareToPlay()
            try AVAudioSession.sharedInstance().setActive(true)
            guard next.play() else { throw NSError(domain: "Spotishit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to play this audio format."]) }
            stopRadio(); player?.stop(); player = next; currentID = id; duration = next.duration; elapsed = 0; playing = true; updateNowPlaying()
        } catch { errorMessage = error.localizedDescription }
    }
    func resume() {
        if let radio { radio.play(); playing = true; updateNowPlaying(); return }
        if let track = current, track.stream != nil { start(track.id); return }
        guard let player else { if let first = tracks.first { play(first.id, in: tracks) }; return }
        do { try AVAudioSession.sharedInstance().setActive(true); playing = player.play(); updateNowPlaying() }
        catch { errorMessage = error.localizedDescription }
    }
    func pause() { radio?.pause(); player?.pause(); playing = false; updateNowPlaying() }
    func toggle() { if playing { pause() } else { resume() } }
    func seek(_ time: Double) { player?.currentTime = min(max(0, time), duration); tick(); updateNowPlaying() }
    func step(_ delta: Int) {
        guard let id = currentID, let index = queue.firstIndex(of: id) else { return }
        if delta < 0 && elapsed > 3 { seek(0); return }
        let next = index + delta
        if queue.indices.contains(next) { start(queue[next]) }
    }
    private func tick() { if let player { elapsed = player.currentTime } }
    private func updateNowPlaying() {
        guard let track = current else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: track.title, MPMediaItemPropertyArtist: track.artist, MPMediaItemPropertyPlaybackDuration: duration, MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed, MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0]
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            if flag, let id = self.currentID, let index = self.queue.firstIndex(of: id), self.queue.indices.contains(index + 1) {
                self.start(self.queue[index + 1])
            } else { self.playing = false; self.elapsed = self.duration; self.updateNowPlaying() }
        }
    }
}

@main
struct SpotishitApp: App {
    @StateObject private var store = PlayerStore()
    var body: some Scene {
        WindowGroup {
            MainView().environmentObject(store)
                .alert("Spotishit", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
                    Button("OK", role: .cancel) { store.errorMessage = nil }
                } message: { Text(store.errorMessage ?? "") }
        }
    }
}

struct MainView: View {
    @EnvironmentObject private var store: PlayerStore
    @State private var importing = false
    @State private var showingPlayer = false
    @State private var query = ""
    private var filtered: [Track] { store.tracks.filter { query.isEmpty || "\($0.title) \($0.artist)".localizedCaseInsensitiveContains(query) } }
    var body: some View {
        TabView {
            ServerLibrary(store: store).tabItem { Label("Server", systemImage: "externaldrive.connected.to.line.below") }
            RadioView(store: store).tabItem { Label("Radio", systemImage: "radio") }
            NavigationStack {
                List {
                    if filtered.isEmpty { Text("Import audio files to start your library.").foregroundStyle(.secondary) }
                    ForEach(filtered) { track in
                        TrackRow(track: track) { store.play(track.id, in: filtered); showingPlayer = true }
                            .contextMenu { Button(track.favorite ? "Remove favorite" : "Add favorite") { store.toggleFavorite(track.id) }
                                Button("Delete from library", role: .destructive) { store.remove([track.id]) } }
                    }
                }
                .navigationTitle("Library")
                .searchable(text: $query)
                .toolbar { Button { importing = true } label: { Image(systemName: "plus") } }
            }.tabItem { Label("Library", systemImage: "music.note.list") }
            NavigationStack {
                List {
                    let favorites = store.tracks.filter(\.favorite)
                    if favorites.isEmpty { Text("Your liked songs will appear here.").foregroundStyle(.secondary) }
                    ForEach(favorites) { track in
                        TrackRow(track: track) { store.play(track.id, in: favorites); showingPlayer = true }
                            .contextMenu { Button("Remove favorite") { store.toggleFavorite(track.id) } }
                    }
                }.navigationTitle("Liked Songs")
            }.tabItem { Label("Liked", systemImage: "heart") }
        }
        .tint(.green)
        .safeAreaInset(edge: .bottom) {
            if let track = store.current {
                HStack {
                    Button { showingPlayer = true } label: {
                        VStack(alignment: .leading) { Text(track.title).font(.headline); Text(track.artist).font(.caption).foregroundStyle(.secondary) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                    Button { store.toggle() } label: { Image(systemName: store.playing ? "pause.fill" : "play.fill") }
                }.padding().background(.regularMaterial)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await store.importFiles(urls) }
            case .failure(let error): store.errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $showingPlayer) { NowPlayingView() }
    }
}

struct TrackRow: View {
    let track: Track
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: "music.note").frame(width: 44, height: 44).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading) { Text(track.title).foregroundStyle(.primary); Text(track.artist).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if track.favorite { Image(systemName: "heart.fill").foregroundStyle(.green) }
            }
        }.buttonStyle(.plain)
    }
}

struct NowPlayingView: View {
    @EnvironmentObject private var store: PlayerStore
    @Environment(\.dismiss) private var dismiss
    @State private var lyrics = false
    @State private var scrub: Double = 0
    @State private var editing = false
    private func time(_ seconds: Double) -> String { let n = Int(max(0, seconds)); return String(format: "%d:%02d", n / 60, n % 60) }
    var body: some View {
        VStack(spacing: 24) {
            HStack { Spacer(); Button("Done") { dismiss() } }.padding(.top)
            Image(systemName: "music.note").font(.system(size: 90)).frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
                .background(.green.opacity(0.18), in: RoundedRectangle(cornerRadius: 24))
            HStack {
                VStack(alignment: .leading) { Text(store.current?.title ?? "Nothing playing").font(.title.bold()); Text(store.current?.artist ?? "").foregroundStyle(.secondary) }
                Spacer()
                if let id = store.currentID { Button { store.toggleFavorite(id) } label: { Image(systemName: store.current?.favorite == true ? "heart.fill" : "heart") } }
            }
            if store.current?.stream != nil {
                Label("Live radio", systemImage: "radio")
            } else {
            Slider(value: Binding(get: { editing ? scrub : min(store.elapsed, max(store.duration, 0.01)) }, set: { scrub = $0 }), in: 0...max(store.duration, 0.01), onEditingChanged: { active in
                if active { scrub = store.elapsed }; editing = active; if !active { store.seek(scrub) }
            })
            HStack { Text(time(editing ? scrub : store.elapsed)); Spacer(); Text(time(store.duration)) }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button("Lyrics") { lyrics = true }
                .sheet(isPresented: $lyrics) {
                    if let track = store.current { LyricsView(track: track) }
                }
            }
            HStack(spacing: 48) {
                Button { store.step(-1) } label: { Image(systemName: "backward.end.fill") }
                Button { store.toggle() } label: { Image(systemName: store.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 62)) }
                Button { store.step(1) } label: { Image(systemName: "forward.end.fill") }
            }.font(.title)
            Spacer(minLength: 0)
        }.padding(24).tint(.green)
    }
}

struct Station: Decodable, Identifiable {
    let stationuuid: String
    let name: String
    let country: String
    let url_resolved: String
    var id: String { stationuuid }
}

enum Catalog {
    static func fetch<T: Decodable>(_ path: String, parameters: [String: String]) async throws -> T {
        guard var parts = URLComponents(string: path) else { throw URLError(.badURL) }
        parts.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Spotishit-iOS/1.0 (https://github.com/NIYordanov25/spotishit)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw URLError(http.statusCode == 404 ? .resourceUnavailable : .badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

struct RadioView: View {
    @ObservedObject var store: PlayerStore
    @State private var query = ""
    @State private var term = ""
    @State private var stations: [Station] = []
    @State private var message = ""
    @State private var loading = false
    @State private var requestID = UUID()

    var body: some View {
        NavigationStack {
            List {
                let saved = store.tracks.filter { $0.stream != nil }
                if !saved.isEmpty {
                    Section("Saved stations") {
                        ForEach(saved) { track in
                            TrackRow(track: track) { store.play(track.id, in: saved) }
                        }
                    }
                }
                Section(term.isEmpty ? "Popular stations" : term) {
                    if loading { ProgressView() }
                    if !message.isEmpty {
                        Text(message)
                        Button("Retry") { requestID = UUID() }
                    }
                    ForEach(stations) { station in
                        Button { store.tune(station) } label: {
                            VStack(alignment: .leading) {
                                Text(station.name).font(.headline)
                                Text(station.country).font(.caption).foregroundStyle(.secondary)
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Radio")
            .searchable(text: $query, prompt: "Station name")
            .onSubmit(of: .search) {
                term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                requestID = UUID()
            }
            .onChange(of: query) { value in
                if value.isEmpty { term = ""; requestID = UUID() }
            }
            .task(id: requestID) {
                loading = true
                stations = []
                message = ""
                defer { if !Task.isCancelled { loading = false } }
                do {
                    let result: [Station] = try await Catalog.fetch(
                        "https://de1.api.radio-browser.info/json/stations/search",
                        parameters: ["name": term, "limit": "100", "hidebroken": "true", "order": "votes", "reverse": "true"])
                    try Task.checkCancellation()
                    stations = result.filter { $0.url_resolved.hasPrefix("https://") }
                    if stations.isEmpty { message = "No HTTPS stations found." }
                } catch {
                    if !Task.isCancelled { message = error.localizedDescription }
                }
            }
        }
    }
}

struct LyricsView: View {
    struct Result: Decodable { let plainLyrics: String? }
    let track: Track
    @State private var content = "Looking up lyrics…"
    var body: some View {
        NavigationStack {
            ScrollView {
                Text(content).frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .navigationTitle(track.title)
            .navigationBarTitleDisplayMode(.inline)
            .task(id: track.id) {
                do {
                    let result: Result = try await Catalog.fetch("https://lrclib.net/api/get",
                        parameters: ["track_name": track.title, "artist_name": track.artist])
                    try Task.checkCancellation()
                    content = result.plainLyrics ?? "No lyrics available."
                } catch {
                    if !Task.isCancelled { content = error.localizedDescription }
                }
            }
        }
    }
}
private final class DAVListing: NSObject, XMLParserDelegate {
    private var href = ""
    private var reading = false
    private var directory = false
    private var entries: [(String, Bool)] = []

    func parse(_ data: Data, at base: URL) throws -> [URL] {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        guard parser.parse() else { throw URLError(.cannotParseResponse) }
        var seen = Set<URL>()
        return entries.compactMap { path, folder -> URL? in
            guard let url = URL(string: path, relativeTo: base)?.absoluteURL.standardized,
                  url.scheme == "https", url.host == base.host, url.port == base.port,
                  url.user == nil, url.password == nil,
                  url.path != base.path, url.deletingLastPathComponent().path == base.path,
                  seen.insert(url).inserted else { return nil }
            if folder { return url.hasDirectoryPath ? url : url.appendingPathComponent("", isDirectory: true) }
            guard ["mp3","m4a","aac","wav","aiff","caf","alac","flac"].contains(url.pathExtension.lowercased()) else { return nil }
            return url
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "response": href = ""; directory = false
        case "href": reading = true
        case "collection": directory = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if reading { href += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "href" { reading = false }
        if elementName == "response" { entries.append((href.trimmingCharacters(in: .whitespacesAndNewlines), directory)) }
    }
}

private final class ServerSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct ServerLibrary: View {
    @ObservedObject var store: PlayerStore
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var folders: [URL] = []
    @State private var entries: [URL] = []
    @State private var search = ""
    @State private var busy = false
    @State private var message = ""

    var body: some View {
        NavigationStack {
            List {
                if folders.isEmpty {
                    Section("Home Server · WebDAV") {
                        TextField("https://server.example/Music/", text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Username (optional)", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Server password", text: $password)
                        Button("Connect") {
                            guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
                                  url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
                                  url.query == nil, url.fragment == nil else {
                                message = "Enter an HTTPS folder URL without embedded credentials."
                                return
                            }
                            browse([url.hasDirectoryPath ? url : url.appendingPathComponent("", isDirectory: true)])
                        }
                    }
                } else {
                    Button("Disconnect") {
                        folders = []
                        entries = []
                        password = ""
                        message = ""
                        search = ""
                    }
                    if folders.count > 1 { Button("Parent folder") { browse(Array(folders.dropLast())) } }
                    TextField("Filter this folder", text: $search)
                    Section("Tap a file to save and play offline") {
                        ForEach(entries.filter { search.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(search) }, id: \.self) { url in
                            Button {
                                if url.hasDirectoryPath { browse(folders + [url]) }
                                else { download(url) }
                            } label: {
                                Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "arrow.down.circle")
                            }
                        }
                    }
                }
            }
            .disabled(busy)
            .navigationTitle(folders.last?.lastPathComponent ?? "Server")
            .safeAreaInset(edge: .top) {
                if busy { ProgressView() }
                if !message.isEmpty { Text(message).font(.footnote).padding() }
            }
        }
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        if !username.isEmpty {
            let encoded = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic " + encoded, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func browse(_ path: [URL]) {
        guard let url = path.last else { return }
        busy = true
        message = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                var listing = request(url)
                listing.httpMethod = "PROPFIND"
                listing.setValue("1", forHTTPHeaderField: "Depth")
                listing.setValue("application/xml", forHTTPHeaderField: "Content-Type")
                listing.httpBody = Data("<propfind xmlns=\"DAV:\"><prop><resourcetype/></prop></propfind>".utf8)
                let (data, response) = try await URLSession.shared.data(for: listing, delegate: ServerSession())
                guard let http = response as? HTTPURLResponse, http.statusCode == 207 else {
                    message = "WebDAV listing failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)). Check the folder URL and login."
                    return
                }
                entries = try DAVListing().parse(data, at: url)
                folders = path
                search = ""
                if entries.isEmpty { message = "No supported audio or folders found." }
            } catch { message = error.localizedDescription }
        }
    }

    private func download(_ url: URL) {
        busy = true
        message = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                let (temp, response) = try await URLSession.shared.download(for: request(url), delegate: ServerSession())
                defer { try? FileManager.default.removeItem(at: temp) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                let file = folder.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: temp, to: file)
                guard try await AVURLAsset(url: file).load(.isPlayable) else { throw URLError(.cannotDecodeContentData) }
                let count = store.tracks.count
                await store.importFiles([file])
                if store.tracks.count > count, let track = store.tracks.last {
                    store.play(track.id, in: [track])
                    message = "Saved to Library"
                }
            } catch { message = error.localizedDescription }
        }
    }
}