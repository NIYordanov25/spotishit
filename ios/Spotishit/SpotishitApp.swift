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
    var archiveID: String?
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
    private let music = MPMusicPlayerController.applicationMusicPlayer
    @Published fileprivate var selectedSong: SongHit?
    private var pendingSong: Int?

    fileprivate func playSong(_ hit: SongHit) async {
        pendingSong = hit.trackId
        let status = await withCheckedContinuation { continuation in
            MPMediaLibrary.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard pendingSong == hit.trackId else { return }
        guard status == .authorized else {
            pendingSong = nil
            errorMessage = "Allow Media & Apple Music access in iPhone Settings to play catalog songs."
            return
        }
        pause()
        pendingSong = hit.trackId
        stopRadio()
        player = nil
        currentID = nil
        queue = []
        selectedSong = hit
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        music.stop()
        music.setQueue(with: [String(hit.trackId)])
        music.prepareToPlay { [weak self] error in
            Task { @MainActor in
                guard let self, self.pendingSong == hit.trackId else { return }
                self.pendingSong = nil
                if let error {
                    self.errorMessage = "Apple Music requires an active subscription and an available track. " + error.localizedDescription
                    self.selectedSong = nil
                    return
                }
                self.music.play()
                self.playing = true
            }
        }
    }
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
    private var endObserver: NSObjectProtocol?
    fileprivate func playArchive(_ file: ArchiveAudio, from record: ArchiveRecord) {
        let url = URL(string: "https://archive.org/download/")!.appendingPathComponent(record.identifier).appendingPathComponent(file.name)
        if let saved = tracks.first(where: { $0.stream == url }) {
            play(saved.id, in: [saved])
            return
        }
        let track = Track(file: "", title: file.title ?? record.title, artist: record.creator ?? "Internet Archive", stream: url, archiveID: record.identifier)
        tracks.append(track)
        save()
        play(track.id, in: [track])
    }
    private func stopRadio() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        radioStatus = nil
        radio?.pause()
        radio = nil
    }
    private var timer: Timer?
    @Published private(set) var queue: [UUID] = []
    @Published var repeatMode = 0
    @Published var lists: [String: [UUID]] = (try? JSONDecoder().decode([String: [UUID]].self, from: UserDefaults.standard.data(forKey: "playlists") ?? Data())) ?? [:] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(lists), forKey: "playlists") }
    }
    func enqueue(_ id: UUID) {
        if currentID == nil { play(id, in: tracks); return }
        guard !queue.contains(id) else { return }
        queue.append(id)
    }
    func shuffleQueue() {
        guard let id = currentID else { return }
        queue = [id] + queue.filter { $0 != id }.shuffled()
    }
    func cover(_ track: Track) -> URL {
        folder.appendingPathComponent(track.id.uuidString + ".cover")
    }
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
                        if item.commonKey == .commonKeyArtwork, let bytes = try? await item.load(.dataValue),
                           let image = UIImage(data: bytes), let thumbnail = await image.byPreparingThumbnail(ofSize: CGSize(width: 720, height: 720)) {
                            try? thumbnail.jpegData(compressionQuality: 0.85)?.write(to: cover(track))
                            continue
                        }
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
            try? FileManager.default.removeItem(at: cover(track))
            for key in Array(lists.keys) { lists[key]?.removeAll { $0 == id } }
            tracks.removeAll { $0.id == id }; queue.removeAll { $0 == id }
        }
        save()
    }
    func play(_ id: UUID, in list: [Track]) {
        queue = list.map(\.id)
        start(id)
    }
    private func start(_ id: UUID) {
        pendingSong = nil
        if selectedSong != nil { music.stop(); selectedSong = nil; playing = false }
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
                if track.archiveID != nil {
                    endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, self.radio?.currentItem === item else { return }
                            if self.repeatMode == 2 { self.start(id) }
                            else { self.pause(); self.seek(0); self.step(1) }
                        }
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
        if selectedSong != nil { music.play(); return }
        if let radio { radio.play(); playing = true; updateNowPlaying(); return }
        if let track = current, track.stream != nil { start(track.id); return }
        guard let player else { if let first = tracks.first { play(first.id, in: tracks) }; return }
        do { try AVAudioSession.sharedInstance().setActive(true); playing = player.play(); updateNowPlaying() }
        catch { errorMessage = error.localizedDescription }
    }
    func pause() { pendingSong = nil; if selectedSong != nil { music.pause() }; radio?.pause(); player?.pause(); playing = false; updateNowPlaying() }
    func toggle() { if playing { pause() } else { resume() } }
    func seek(_ time: Double) {
        if current?.archiveID != nil {
            radio?.seek(to: CMTime(seconds: min(max(0, time), duration), preferredTimescale: 600))
            return
        }
        player?.currentTime = min(max(0, time), duration); tick(); updateNowPlaying() }
    func step(_ delta: Int) {
        guard let id = currentID, let index = queue.firstIndex(of: id) else { return }
        if delta < 0 && elapsed > 3 { seek(0); return }
        let next = index + delta
        if queue.indices.contains(next) { start(queue[next]) }
        else if repeatMode == 1, let wrap = delta > 0 ? queue.first : queue.last { start(wrap) }
    }
    private func tick() { if selectedSong != nil { playing = music.playbackState == .playing; return }; if let radio, current?.archiveID != nil {
            if let seconds = radio.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 { duration = seconds }
            let position = radio.currentTime().seconds
            if position.isFinite { elapsed = max(0, position) }
            return
        }
        if let player { elapsed = player.currentTime } }
    private func updateNowPlaying() {
        guard let track = current else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: track.title, MPMediaItemPropertyArtist: track.artist, MPMediaItemPropertyPlaybackDuration: duration, MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed, MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0]
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            if flag, self.repeatMode == 2, let id = self.currentID { self.start(id); return }
            if flag, let id = self.currentID, let index = self.queue.firstIndex(of: id), self.queue.indices.contains(index + 1) {
                self.start(self.queue[index + 1])
            } else if flag, self.repeatMode == 1, let first = self.queue.first { self.start(first) }
            else { self.playing = false; self.elapsed = self.duration; self.updateNowPlaying() }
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
            HomeScreen(store: store, importing: $importing).tabItem { Label("Home", systemImage: "house.fill") }
            FreeSearch().tabItem { Label("Search", systemImage: "magnifyingglass") }
            NavigationStack {
                List {
                    if filtered.isEmpty { Text("Import audio files to start your library.").foregroundStyle(.secondary) }
                    ForEach(filtered) { track in
                        TrackRow(track: track) { store.play(track.id, in: filtered); showingPlayer = true }
                            .contextMenu {
                                Button("Add to queue") { store.enqueue(track.id) }
                                Menu("Add to playlist") {
                                    ForEach(store.lists.keys.sorted(), id: \.self) { name in
                                        Button(name) { if store.lists[name]?.contains(track.id) == false { store.lists[name]?.append(track.id) } }
                                    }
                                }
                                Button(track.favorite ? "Remove favorite" : "Add favorite") { store.toggleFavorite(track.id) }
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
        .preferredColorScheme(.dark)
        .tint(Color(red: 0.12, green: 0.84, blue: 0.38))
        .safeAreaInset(edge: .bottom) {
            if let song = store.selectedSong {
                HStack {
                    VStack(alignment: .leading) {
                        Text(song.trackName).font(.headline).lineLimit(1)
                        Text(song.artistName).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { store.toggle() } label: { Image(systemName: store.playing ? "pause.fill" : "play.fill") }
                }.padding().background(.regularMaterial)
            } else if let track = store.current {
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
                CoverArt(track: track).frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 7))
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
    @State private var showingQueue = false
    @State private var lyrics = false
    @State private var scrub: Double = 0
    @State private var editing = false
    private func time(_ seconds: Double) -> String { let n = Int(max(0, seconds)); return String(format: "%d:%02d", n / 60, n % 60) }
    var body: some View {
        VStack(spacing: 24) {
            HStack { Spacer(); Button("Done") { dismiss() } }.padding(.top)
            if let track = store.current {
                CoverArt(track: track).aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 16))
            }
            HStack {
                VStack(alignment: .leading) { Text(store.current?.title ?? "Nothing playing").font(.title.bold()); Text(store.current?.artist ?? "").foregroundStyle(.secondary) }
                Spacer()
                if let id = store.currentID { Button { store.toggleFavorite(id) } label: { Image(systemName: store.current?.favorite == true ? "heart.fill" : "heart") } }
            }
            if store.current?.stream != nil && store.current?.archiveID == nil {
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
            HStack(spacing: 26) {
                Button { store.shuffleQueue() } label: { Image(systemName: "shuffle") }.accessibilityLabel("Shuffle queue")
                Button { store.step(-1) } label: { Image(systemName: "backward.end.fill") }
                Button { store.toggle() } label: { Image(systemName: store.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 62)) }
                Button { store.step(1) } label: { Image(systemName: "forward.end.fill") }
                Button { store.repeatMode = (store.repeatMode + 1) % 3 } label: {
                    Image(systemName: store.repeatMode == 2 ? "repeat.1" : "repeat").foregroundStyle(store.repeatMode == 0 ? Color.secondary : Color.green)
                }.accessibilityLabel("Repeat mode")
            }.font(.title2)
            Button("Play queue") { showingQueue = true }.sheet(isPresented: $showingQueue) {
                NavigationStack {
                    List {
                        ForEach(store.queue, id: \.self) { id in
                            if let track = store.tracks.first(where: { $0.id == id }) {
                                Button { store.play(id, in: store.queue.compactMap { key in store.tracks.first { $0.id == key } }) } label: {
                                    Label(track.title, systemImage: id == store.currentID ? "speaker.wave.2.fill" : "music.note")
                                }
                            }
                        }
                    }.navigationTitle("Play queue")
                }
            }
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
                let saved = store.tracks.filter { $0.stream != nil && $0.archiveID == nil }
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
private struct CoverArt: View {
    let track: Track
    @EnvironmentObject private var store: PlayerStore
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.teal.opacity(0.7), Color.indigo.opacity(0.45)], startPoint: .topLeading, endPoint: .bottomTrailing)
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Image(systemName: track.stream == nil ? "music.note" : "radio").font(.title) }
        }.clipped().task(id: track.id) {
            image = nil
            let url = store.cover(track)
            let data = await Task.detached { try? Data(contentsOf: url) }.value
            if !Task.isCancelled { image = data.flatMap { UIImage(data: $0) } }
        }
    }
}

private struct HomeScreen: View {
    @ObservedObject var store: PlayerStore
    @Binding var importing: Bool
    @State private var name = ""
    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { RadioView(store: store) } label: { Label("Live radio", systemImage: "radio") }
                    NavigationLink { ServerLibrary(store: store) } label: { Label("Home Server · WebDAV", systemImage: "externaldrive") }
                    Button { importing = true } label: { Label("Import audio", systemImage: "plus.circle") }
                }
                Section("Playlists") {
                    HStack {
                        TextField("New playlist", text: $name)
                        Button("Create") {
                            let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !key.isEmpty, store.lists[key] == nil else { return }
                            store.lists[key] = []
                            name = ""
                        }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    ForEach(store.lists.keys.sorted(), id: \.self) { key in
                        NavigationLink(key) { PlaylistScreen(store: store, name: key) }
                            .swipeActions { Button("Delete", role: .destructive) { store.lists.removeValue(forKey: key) } }
                    }
                }
                Section("Recently added") {
                    ForEach(Array(store.tracks.suffix(10).reversed())) { track in
                        TrackRow(track: track) { store.play(track.id, in: Array(store.tracks.reversed())) }
                    }
                }
            }.navigationTitle("Home")
        }
    }
}

private struct PlaylistScreen: View {
    @ObservedObject var store: PlayerStore
    let name: String
    private var songs: [Track] {
        (store.lists[name] ?? []).compactMap { id in store.tracks.first { $0.id == id } }
    }
    var body: some View {
        List {
            if songs.isEmpty { Text("Hold a song in Library and choose Add to playlist.") }
            else {
                Button("Shuffle play") {
                    let order = songs.shuffled()
                    if let first = order.first { store.play(first.id, in: order) }
                }
            }
            ForEach(songs) { track in
                TrackRow(track: track) { store.play(track.id, in: songs) }
            }.onDelete { offsets in store.lists[name]?.remove(atOffsets: offsets) }
             .onMove { offsets, target in store.lists[name]?.move(fromOffsets: offsets, toOffset: target) }
        }.navigationTitle(name).toolbar { EditButton() }
    }
}

private struct SongHit: Decodable, Identifiable {
    let trackId: Int
    let artistName: String
    let trackName: String
    let artworkUrl100: URL?
    let trackViewUrl: URL?
    var id: Int { trackId }

    init(_ match: MatchResult) {
        trackId = Int(match.trackId) ?? 0
        artistName = match.artist
        trackName = match.title
        artworkUrl100 = match.artworkUrl.flatMap(URL.init(string:))
        trackViewUrl = nil
    }
}

private struct MusicSearch: View {
    @EnvironmentObject private var store: PlayerStore
    struct Response: Decodable { let results: [SongHit] }
    @State private var query = ""
    @State private var results: [SongHit] = []
    @State private var message = "Search Apple Music for a song or artist."
    @State private var request = UUID()
    var body: some View {
        NavigationStack {
            List {
                if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                ForEach(results) { hit in
                    Button { Task { await store.playSong(hit) } } label: {
                        HStack {
                            AsyncImage(url: hit.artworkUrl100) { image in image.resizable() } placeholder: { Color.gray.opacity(0.25) }
                                .frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading) {
                                Text(hit.trackName).font(.headline).foregroundStyle(.primary)
                                Text(hit.artistName).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.fill")
                        }
                    }.buttonStyle(.plain)
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Songs and artists")
            .onSubmit(of: .search) { request = UUID() }
            .onChange(of: query) { value in if value.isEmpty { request = UUID() } }
            .task(id: request) {
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                results = []
                guard !term.isEmpty else { message = "Search Apple Music for a song or artist."; return }
                message = "Searching…"
                do {
                    let provider = MusicKitProvider()
                    guard await provider.authorize() else {
                        message = "Allow Apple Music access in Settings."
                        return
                    }
                    let matches = try await provider.search(query: term, limit: 25)
                    try Task.checkCancellation()
                    results = matches.compactMap { Int($0.trackId) == nil ? nil : SongHit($0) }
                    message = results.isEmpty ? "No songs found." : "Tap to play · Apple Music subscription required"
                } catch { if !Task.isCancelled { message = error.localizedDescription } }
            }
        }
    }
}
private struct ArchiveAudio: Decodable, Identifiable {
    let name: String
    let title: String?
    var id: String { name }
}

private struct ArchiveRecord: Decodable, Identifiable {
    let identifier: String
    let title: String
    let creator: String?
    var id: String { identifier }
    enum CodingKeys: String, CodingKey { case identifier, title, creator }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try fields.decode(String.self, forKey: .identifier)
        title = (try? fields.decode(String.self, forKey: .title)) ?? identifier
        creator = (try? fields.decode(String.self, forKey: .creator)) ??
            (try? fields.decode([String].self, forKey: .creator))?.joined(separator: ", ")
    }
}

private struct ArchiveTracks: View {
    @EnvironmentObject private var store: PlayerStore
    let record: ArchiveRecord
    struct Metadata: Decodable {
        struct Rights: Decodable { let licenseurl: String? }
        let metadata: Rights
        let files: [ArchiveAudio]
    }
    @State private var songs: [ArchiveAudio] = []
    @State private var status = "Loading tracks…"
    var body: some View {
        List {
            if !status.isEmpty { Text(status) }
            ForEach(songs) { file in
                Button { store.playArchive(file, from: record) } label: {
                    Label(file.title ?? file.name, systemImage: "play.circle.fill")
                }
            }
            if let url = URL(string: "https://archive.org/details/")?.appendingPathComponent(record.identifier) {
                Link("Internet Archive · Source and rights", destination: url)
            }
        }
        .navigationTitle(record.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                let info: Metadata = try await Catalog.fetch("https://archive.org/metadata/" + record.identifier, parameters: [:])
                guard let license = info.metadata.licenseurl,
                      ["https://creativecommons.org/publicdomain/zero/1.0/", "http://creativecommons.org/publicdomain/zero/1.0/"].contains(license) else {
                    status = "This item has no verified CC0 label."
                    return
                }
                songs = info.files.filter { file in
                    file.name.lowercased().hasSuffix(".mp3") && !file.name.contains("/") && !file.name.lowercased().contains("_sample.")
                }
                status = songs.isEmpty ? "No MP3 tracks available." : ""
            } catch { status = error.localizedDescription }
        }
    }
}

private struct FreeSearch: View {
    struct Response: Decodable {
        struct Page: Decodable { let docs: [ArchiveRecord] }
        let response: Page
    }
    @State private var query = ""
    @State private var term = ""
    @State private var records: [ArchiveRecord] = []
    @State private var message = ""
    var body: some View {
        NavigationStack {
            List {
                Section("Internet Archive · CC0") {
                    if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                    ForEach(records) { record in
                        NavigationLink { ArchiveTracks(record: record) } label: {
                            VStack(alignment: .leading) {
                                Text(record.title).font(.headline)
                                if let artist = record.creator { Text(artist).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                NavigationLink("Apple Music · Subscription") { MusicSearch() }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Song, artist or genre")
            .onSubmit(of: .search) { term = query }
            .onChange(of: query) { value in if value.isEmpty { term = "" } }
            .task(id: term) {
                records = []
                let words = term.split { !$0.isLetter && !$0.isNumber }.prefix(10).map { "\"" + String($0) + "\"" }.joined(separator: " AND ")
                let filter = words.isEmpty ? "subject:music" : "(title:(\(words)) OR creator:(\(words)) OR subject:(\(words)))"
                message = "Searching…"
                do {
                    let request = "mediatype:audio AND (format:\"VBR MP3\" OR format:\"MP3\") AND (licenseurl:\"https://creativecommons.org/publicdomain/zero/1.0/\" OR licenseurl:\"http://creativecommons.org/publicdomain/zero/1.0/\") AND " + filter
                    let result: Response = try await Catalog.fetch("https://archive.org/advancedsearch.php",
                        parameters: ["q": request, "fl[]": "identifier,title,creator", "rows": "40", "output": "json"])
                    try Task.checkCancellation()
                    records = result.response.docs
                    message = records.isEmpty ? "No CC0 matches. Try a different artist or genre." : "Choose a release, then tap a track to play."
                } catch { if !Task.isCancelled { message = error.localizedDescription } }
            }
        }
    }
}