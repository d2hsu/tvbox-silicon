import Foundation

/// Importing a playlist by its share link (#3121, #4792): the listener pastes what NetEase Cloud Music
/// or QQ Music hands out for "share", the importer reads the playlist's public page or API and adds it
/// to the liked collections, where it opens and plays like any other. No account is involved.
public enum MusicImportError: LocalizedError, Equatable, Sendable {
    /// Nothing in the pasted text is a playlist link the importer knows.
    case notALink
    /// A NetEase or QQ Music link, but not a playlist's (a song, an album, an artist).
    case unsupportedKind
    /// The link is a playlist's, but the service has no public playlist under it.
    case notFound
    /// The service could not be reached at all.
    case unreachable

    public var errorDescription: String? {
        switch self {
        case .notALink: L10n.text("This is not a playlist link Yingxia knows. Share a playlist in NetEase Cloud Music or QQ Music and paste what it gives you.")
        case .unsupportedKind: L10n.text("Only playlists can be imported for now, not songs or albums.")
        case .notFound: L10n.text("This playlist doesn't exist or isn't public.")
        case .unreachable: L10n.text("The music service couldn't be reached. Check the network and try again.")
        }
    }
}

/// A playlist as its link names it: the platform and the ID the link carries.
public struct MusicPlaylistReference: Equatable, Sendable {
    public var platform: MusicPlatform
    public var id: String
    public init(platform: MusicPlatform, id: String) { self.platform = platform; self.id = id }
}

/// What a pasted text or a URL parses into.
public enum MusicPlaylistLinkParse: Equatable, Sendable {
    /// A playlist reference, ready to look up.
    case reference(MusicPlaylistReference)
    /// A short share link (`163cn.tv`, `c6.y.qq.com`) whose target only a redirect knows.
    case resolve(URL)
    case failure(MusicImportError)
}

public enum MusicPlaylistLinkParser {
    /// The first URL in a pasted text. Share sheets wrap the link in a sentence; trailing
    /// punctuation the sentence ends with is not part of it.
    public static func extractURL(_ text: String) -> URL? {
        guard let range = text.range(of: #"https?://[^\s"'<>（）()，。；、]+"#, options: .regularExpression) else { return nil }
        var candidate = String(text[range])
        while let last = candidate.last, ".,;:!?)]}>'\"、。，；！？）】」".contains(last) { candidate.removeLast() }
        return URL(string: candidate)
    }

    public static func parse(_ text: String) -> MusicPlaylistLinkParse {
        guard let url = extractURL(text) else { return .failure(.notALink) }
        return parse(url: url)
    }

    public static func parse(url: URL) -> MusicPlaylistLinkParse {
        guard let host = url.host?.lowercased() else { return .failure(.notALink) }
        if host == "163cn.tv" || host == "c6.y.qq.com" { return .resolve(url) }

        if host == "music.163.com" || host == "www.music.163.com" || host == "m.music.163.com" {
            // New-style links are paths; the old web player routes everything through the fragment.
            for route in [url.path, url.fragment ?? ""] {
                guard let id = Self.numericID(route, path: "/playlist", query: url.query) else { continue }
                return .reference(MusicPlaylistReference(platform: .netease, id: id))
            }
            return .failure(.unsupportedKind)
        }

        if host == "y.qq.com" || host == "www.y.qq.com" {
            // https://y.qq.com/n/ryqq/playlist/1234567
            if let id = url.path.split(separator: "/").last, url.path.contains("/playlist/"), id.allSatisfy(\.isNumber), !id.isEmpty {
                return .reference(MusicPlaylistReference(platform: .qq, id: String(id)))
            }
            return .failure(.unsupportedKind)
        }
        if host == "i.y.qq.com" {
            // https://i.y.qq.com/n2/m/share/details/taoge.html?id=1234567
            if url.path.hasSuffix("taoge.html"), let id = Self.queryValue("id", in: url.query), id.allSatisfy(\.isNumber), !id.isEmpty {
                return .reference(MusicPlaylistReference(platform: .qq, id: id))
            }
            return .failure(.unsupportedKind)
        }
        return .failure(.notALink)
    }

    /// A playlist ID out of a route like `/playlist` or `/m/playlist`, whose `id` sits in the URL's
    /// query — or, for fragment routes, in the fragment's own (`#/playlist?id=…`).
    private static func numericID(_ route: String, path: String, query: String?) -> String? {
        guard !route.isEmpty else { return nil }
        let parts = route.split(separator: "?", maxSplits: 1).map(String.init)
        let routePath = parts[0]
        guard routePath == path || routePath == "/m" + path else { return nil }
        let routeQuery = parts.count > 1 ? parts[1] : query
        guard let id = queryValue("id", in: routeQuery), id.allSatisfy(\.isNumber), !id.isEmpty else { return nil }
        return id
    }

    static func queryValue(_ name: String, in query: String?) -> String? {
        guard let query else { return nil }
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && kv[0] == name { return kv[1].removingPercentEncoding ?? String(kv[1]) }
        }
        return nil
    }
}

/// Resolves a pasted link to the playlist it names, short links through their redirects.
public struct MusicPlaylistImporter: Sendable {
    let transport: MusicTransport
    static let timeout: TimeInterval = 8

    public init(transport: MusicTransport = URLSessionMusicTransport()) { self.transport = transport }

    public func `import`(_ text: String) async throws -> MusicCollection {
        var outcome = MusicPlaylistLinkParser.parse(text)
        for _ in 0..<3 {
            switch outcome {
            case .reference(let reference): return try await detail(reference)
            case .failure(let error): throw error
            case .resolve(let url):
                let response: MusicHTTPResponse
                do {
                    response = try await transport.send(MusicHTTP.request(url, timeout: Self.timeout), limit: 1024)
                } catch let error as URLError {
                    throw MusicImportError.unreachableError(error)
                }
                guard let final = response.url, final != url else { throw MusicImportError.notALink }
                outcome = MusicPlaylistLinkParser.parse(url: final)
            }
        }
        throw MusicImportError.notALink
    }

    /// The playlist's public metadata, as the platform's own detail answer carries it.
    private func detail(_ reference: MusicPlaylistReference) async throws -> MusicCollection {
        do {
            switch reference.platform {
            case .netease:
                let catalog = NeteaseMusicCatalog(transport: transport)
                let url = MusicHTTP.url("https://music.163.com/api/v6/playlist/detail", [("id", reference.id), ("n", "1000")])
                guard let collection = NeteaseMusicCatalog.playlistDetail(try await catalog.neteaseJSON(url)) else { throw MusicImportError.notFound }
                return collection
            case .qq:
                let catalog = QQMusicCatalog(transport: transport)
                let json = try await catalog.call(module: "music.srfDissInfo.aiDissInfo", method: "uniform_get_Dissinfo", param: [
                    "disstid": Int(reference.id) ?? 0, "userinfo": 1, "tag": 1, "is_pc": 1, "orderlist": 1,
                    "song_begin": 0, "song_num": 1, "onlysonglist": 0,
                ])
                guard let collection = QQMusicCatalog.playlistDetail(json) else { throw MusicImportError.notFound }
                return collection
            default:
                throw MusicImportError.notALink
            }
        } catch let error as MusicImportError {
            throw error
        } catch let error as URLError {
            throw MusicImportError.unreachableError(error)
        } catch {
            throw MusicImportError.notFound
        }
    }
}

private extension MusicImportError {
    /// Connectivity failures keep their own wording; everything else a detail lookup throws
    /// (a refusal, a missing document) reads as a playlist that isn't there.
    static func unreachableError(_ error: URLError) -> MusicImportError {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            .unreachable
        default:
            .notFound
        }
    }
}
