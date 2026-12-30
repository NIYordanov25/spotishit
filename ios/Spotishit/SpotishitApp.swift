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
            if currentID == id { player?.stop(); player = nil; currentID = nil; playing = false; elapsed = 0; duration = 0; MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(track.file))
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
            let next = try AVAudioPlayer(contentsOf: folder.appendingPathComponent(track.file))
            next.delegate = self; next.prepareToPlay()
            try AVAudioSession.sharedInstance().setActive(true)
            guard next.play() else { throw NSError(domain: "Spotishit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to play this audio format."]) }
            player?.stop(); player = next; currentID = id; duration = next.duration; elapsed = 0; playing = true; updateNowPlaying()
        } catch { errorMessage = error.localizedDescription }
    }
    func resume() {
        guard let player else { if let first = tracks.first { play(first.id, in: tracks) }; return }
        do { try AVAudioSession.sharedInstance().setActive(true); playing = player.play(); updateNowPlaying() }
        catch { errorMessage = error.localizedDescription }
    }
    func pause() { player?.pause(); playing = false; updateNowPlaying() }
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
            Slider(value: Binding(get: { editing ? scrub : min(store.elapsed, max(store.duration, 0.01)) }, set: { scrub = $0 }), in: 0...max(store.duration, 0.01), onEditingChanged: { active in
                if active { scrub = store.elapsed }; editing = active; if !active { store.seek(scrub) }
            })
            HStack { Text(time(editing ? scrub : store.elapsed)); Spacer(); Text(time(store.duration)) }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 48) {
                Button { store.step(-1) } label: { Image(systemName: "backward.end.fill") }
                Button { store.toggle() } label: { Image(systemName: store.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 62)) }
                Button { store.step(1) } label: { Image(systemName: "forward.end.fill") }
            }.font(.title)
            Spacer(minLength: 0)
        }.padding(24).tint(.green)
    }
}
