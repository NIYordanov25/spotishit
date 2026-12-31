import Foundation
import MusicKit

protocol MediaSourceProvider {
    func pluginInfo() -> PluginInfo
    func search(query: String, limit: Int) async throws -> [MatchResult]
    func match(isrc: String, title: String, artist: String, durationMs: Int) async throws -> MatchResult?
    func resolveStream(trackId: String) async throws -> StreamResult
}

struct PluginInfo {
    let id: String
    let name: String
    let version: String
    let status: PluginStatus
}

enum PluginStatus {
    case ready, needsAuthorization(String), failed(String)
}

struct MatchResult {
    let trackId: String
    let title: String
    let artist: String
    let artworkUrl: String?
    let durationMs: Int
    let isrc: String?
}

struct StreamResult {
    let url: URL
    let durationMs: Int
    let format: String
}

enum PluginFailure: Error, LocalizedError {
    case entitlement(String)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .entitlement(let message), .notFound(let message): return message
        }
    }
}

final class MusicKitProvider: MediaSourceProvider {
    func pluginInfo() -> PluginInfo {
        let status: PluginStatus = MusicAuthorization.currentStatus == .authorized
            ? .ready : .needsAuthorization("Allow Apple Music access.")
        return PluginInfo(id: "com.spotishit.musickit", name: "Apple Music", version: "1.0.0", status: status)
    }

    func authorize() async -> Bool {
        await MusicAuthorization.request() == .authorized
    }

    func search(query: String, limit: Int) async throws -> [MatchResult] {
        var request = MusicCatalogSearchRequest(term: query, types: [Song.self])
        request.limit = max(1, min(limit, 25))
        return try await request.response().songs.map { $0.toMatchResult() }
    }

    func match(isrc: String, title: String, artist: String, durationMs: Int) async throws -> MatchResult? {
        let code = isrc.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !code.isEmpty {
            var request = MusicCatalogResourceRequest<Song>(matching: \.isrc, equalTo: code)
            request.limit = 5
            if let song = try await request.response().items.first {
                return song.toMatchResult()
            }
        }
        let candidates = try await search(query: "\(title) \(artist)", limit: 10)
        let target = Normalizer.normalize("\(title) \(artist)")
        let best = candidates.map { candidate in
            (candidate, Fuzzy.score(target, Normalizer.normalize("\(candidate.title) \(candidate.artist)")) +
                Fuzzy.durationBonus(Double(candidate.durationMs) / 1000, targetMs: durationMs))
        }.max { $0.1 < $1.1 }
        guard let best, best.1 >= 60 else { return nil }
        return best.0
    }

    private func fetchSong(id: String) async throws -> Song {
        var request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(id))
        request.limit = 1
        guard let song = try await request.response().items.first else {
            throw PluginFailure.notFound("Track \(id) was not found.")
        }
        return song
    }

    func resolveStream(trackId: String) async throws -> StreamResult {
        let subscription = try await MusicSubscription.current
        guard subscription.canPlayCatalogContent else {
            throw PluginFailure.entitlement("An active Apple Music subscription is required.")
        }
        let song = try await fetchSong(id: trackId)
        var components = URLComponents()
        components.scheme = "musickit"
        components.host = "song"
        components.path = "/" + trackId
        guard let url = components.url else { throw PluginFailure.notFound("Invalid song ID.") }
        return StreamResult(url: url, durationMs: Int((song.duration ?? 0) * 1000), format: "musickit:application-music-player")
    }
}

extension Song {
    func toMatchResult() -> MatchResult {
        MatchResult(trackId: id.rawValue, title: title, artist: artistName,
                    artworkUrl: artwork?.url(width: 512, height: 512)?.absoluteString,
                    durationMs: Int((duration ?? 0) * 1000), isrc: isrc)
    }
}

enum Normalizer {
    static func normalize(_ value: String) -> String {
        value.lowercased().folding(options: .diacriticInsensitive, locale: .current)
            .replacingOccurrences(of: #"[^\w\s]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

enum Fuzzy {
    static func score(_ a: String, _ b: String) -> Int {
        let source = Array(a), target = Array(b)
        guard !source.isEmpty, !target.isEmpty else { return 0 }
        var previous = Array(0...target.count)
        for (i, character) in source.enumerated() {
            var current = [i + 1]
            for (j, other) in target.enumerated() {
                current.append(min(current[j] + 1, previous[j + 1] + 1,
                                   previous[j] + (character == other ? 0 : 1)))
            }
            previous = current
        }
        return Int(100 * (1 - Double(previous[target.count]) / Double(max(source.count, target.count))))
    }

    static func durationBonus(_ seconds: Double, targetMs: Int) -> Int {
        guard targetMs > 0, seconds > 0 else { return 0 }
        let delta = abs(Int(seconds * 1000) - targetMs)
        if delta < 2000 { return 15 }
        if delta < 5000 { return 5 }
        if delta > 15000 { return -20 }
        return 0
    }
}
