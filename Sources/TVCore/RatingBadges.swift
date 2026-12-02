import Foundation

/// Douban's and IMDb's scores for one TMDB title, for the badges on Discover's poster cards.
/// Neither source has a public search that answers without a login, so both ids come from
/// Wikidata, which stores TMDB's id beside Douban's (P4529) and IMDb's (P345): one query for
/// both. A title a source doesn't know shows no badge for it; nothing falls back to TMDB's.
public enum RatingBadges {
    public struct Score: Codable, Hashable, Sendable {
        public let value: Double
        public let count: Int
    }
    public struct Scores: Codable, Hashable, Sendable {
        public let douban: Score?
        public let imdb: Score?
    }

    /// Fewer ratings than this say nothing.
    static let fewestRatings = 10
    private static let userAgent = "Yingxia/1 (https://yingxia.getmegaportal.com)"

    /// Both scores for a TMDB title, from the cache or the network; a source that doesn't know
    /// the title comes back nil. Nil itself on network failure, so the card just stays plain.
    public static func scores(tmdbID: Int, mediaType: TMDBMatch.MediaType, session: URLSession = .shared) async -> Scores? {
        let key = "\(mediaType.rawValue)-\(tmdbID)"
        if let cached = Cache.read(key) { return cached.scores }
        do {
            let ids = try await externalIDs(tmdbID: tmdbID, mediaType: mediaType, session: session)
            async let douban = doubanScore(id: ids.douban, mediaType: mediaType, session: session)
            async let imdb = imdbScore(id: ids.imdb, session: session)
            let scores = await Scores(douban: douban, imdb: imdb)
            let found = scores.douban != nil || scores.imdb != nil
            Cache.write(key, Entry(scores: scores, date: Date(), lasts: found ? 2 * 86_400 : 7 * 86_400))
            return scores
        } catch {
            return nil   // offline, or a source is limiting this address: ask again next time
        }
    }

    /// The Douban and IMDb ids Wikidata keeps beside the TMDB id (P4947 films, P4983 series).
    static func externalIDs(tmdbID: Int, mediaType: TMDBMatch.MediaType, session: URLSession) async throws -> (douban: String?, imdb: String?) {
        let property = mediaType == .movie ? "P4947" : "P4983"
        let query = "SELECT ?d ?i WHERE { ?s wdt:\(property) \"\(tmdbID)\" . OPTIONAL { ?s wdt:P4529 ?d } OPTIONAL { ?s wdt:P345 ?i } } LIMIT 1"
        var parts = URLComponents(string: "https://query.wikidata.org/sparql")!
        parts.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "format", value: "json")]
        var request = URLRequest(url: parts.url!, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/sparql-results+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TVError.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = (root["results"] as? [String: Any])?["bindings"] as? [[String: Any]] else { return (nil, nil) }
        let row = rows.first ?? [:]
        let douban = ((row["d"] as? [String: Any])?["value"] as? String).flatMap { !$0.isEmpty && $0.allSatisfy(\.isNumber) ? $0 : nil }
        let imdb = ((row["i"] as? [String: Any])?["value"] as? String).flatMap {
            $0.range(of: #"^tt[0-9]{5,12}$"#, options: .regularExpression) != nil ? $0 : nil
        }
        return (douban, imdb)
    }

    /// Douban's score, from the API its mobile site uses, with its Referer, on the device.
    static func doubanScore(id: String?, mediaType: TMDBMatch.MediaType, session: URLSession) async -> Score? {
        guard let id else { return nil }
        let path = mediaType == .movie ? "movie" : "tv"
        var request = URLRequest(url: URL(string: "https://m.douban.com/rexxar/api/v2/\(path)/\(id)")!, timeoutInterval: 15)
        request.setValue(DoubanCatalog.referer, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rating = root["rating"] as? [String: Any],
              let value = (rating["value"] as? NSNumber)?.doubleValue, value > 0,
              let count = (rating["count"] as? NSNumber)?.intValue, count >= fewestRatings else { return nil }
        return Score(value: value, count: count)
    }

    /// IMDb's score, from the GraphQL its own site uses, without a key.
    static func imdbScore(id: String?, session: URLSession) async -> Score? {
        guard let id else { return nil }
        let query = "query { title(id: \"\(id)\") { ratingsSummary { aggregateRating voteCount } } }"
        var request = URLRequest(url: URL(string: "https://api.graphql.imdb.com/")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.imdb.com", forHTTPHeaderField: "Origin")
        request.setValue("https://www.imdb.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let summary = ((root["data"] as? [String: Any])?["title"] as? [String: Any])?["ratingsSummary"] as? [String: Any],
              let value = (summary["aggregateRating"] as? NSNumber)?.doubleValue, value > 0,
              let count = (summary["voteCount"] as? NSNumber)?.intValue, count >= fewestRatings else { return nil }
        return Score(value: value, count: count)
    }

    /// "豆瓣 8.7  IMDb 7.9" for a caption line; empty when neither source knows the title.
    public static func line(_ scores: Scores) -> String {
        var parts: [String] = []
        if let douban = scores.douban { parts.append(L10n.text("Douban") + " " + String(format: "%.1f", douban.value)) }
        if let imdb = scores.imdb { parts.append("IMDb " + String(format: "%.1f", imdb.value)) }
        return parts.joined(separator: "  ")
    }

    // MARK: Cache

    struct Entry: Codable {
        let scores: Scores?
        let date: Date
        let lasts: TimeInterval
    }

    /// Scores move slowly: kept on the device for a couple of days. A title no source knows is
    /// remembered longer, so a shelf doesn't ask Wikidata again each time it shows.
    enum Cache {
        private static let defaultsKey = "rating.badges.v1"
        private static let lock = NSLock()

        static func read(_ key: String) -> Entry? {
            lock.withLock {
                guard let entry = load()[key], entry.date.addingTimeInterval(entry.lasts) > Date() else { return nil }
                return entry
            }
        }

        static func write(_ key: String, _ entry: Entry) {
            lock.withLock {
                var all = load().filter { $0.value.date.addingTimeInterval($0.value.lasts) > Date() }
                all[key] = entry
                if all.count > 400 { all = Dictionary(uniqueKeysWithValues: all.sorted { $0.value.date > $1.value.date }.prefix(400).map { ($0.key, $0.value) }) }
                if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: defaultsKey) }
            }
        }

        private static func load() -> [String: Entry] {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
        }
    }
}
