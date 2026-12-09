import Foundation

extension QQMusicCatalog: MusicCollectionSource {
    public func searchCollections(_ query: String, kind: MusicCollection.Kind, page: Int) async throws -> [MusicCollection] {
        let json = try await call(module: "music.search.SearchCgiService", method: "DoSearchForQQMusicMobile", param: [
            "query": query, "num_per_page": Self.pageSize, "page_num": page, "search_type": kind == .album ? 2 : 3,
            "searchid": String(UInt64.random(in: 1_000_000_000...9_999_999_999)),
        ])
        return Self.parseCollections(json, kind: kind)
    }

    public func tracks(of collection: MusicCollection) async throws -> [MusicTrack] {
        if let chart = Self.chartID(collection) { return try await chartTracks(chart) }
        switch collection.kind {
        case .album:
            var tracks: [MusicTrack] = []
            while tracks.count < MusicCollections.trackLimit {
                let json = try await call(module: "music.musichallAlbum.AlbumSongList", method: "GetAlbumSongList",
                                          param: ["albumMid": collection.collectionID, "begin": tracks.count, "num": 100, "order": 2])
                let (page, total) = Self.parseAlbum(json)
                tracks += page
                if page.isEmpty || tracks.count >= total { break }
            }
            return tracks
        case .playlist:
            if collection.collectionID == Self.likedSongsID {
                guard let account = await MusicAccountStore.shared.account(for: .qq) else { throw MusicProviderError.authRequired }
                let json = try await call(module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss", param: [
                    "disstid": 0, "dirid": 201, "userinfo": true, "tag": true, "orderlist": true, "optype": 0,
                    "enc_host_uin": account.extra["encryptUin"] ?? account.userID, "song_begin": 0, "song_num": MusicCollections.trackLimit, "onlysonglist": 1,
                ])
                return Self.parsePlaylist(json)
            }
            let json = try await call(module: "music.srfDissInfo.aiDissInfo", method: "uniform_get_Dissinfo", param: [
                "disstid": Int(collection.collectionID) ?? 0, "userinfo": 1, "tag": 1, "is_pc": 1, "orderlist": 1,
                "song_begin": 0, "song_num": MusicCollections.trackLimit, "onlysonglist": 0,
            ])
            return Self.parsePlaylist(json)
        }
    }

    /// One call to QQ's music gateway; a code other than 0 is a failure. A signed-in account
    /// calls with its uin and cookies, which its private playlists require.
    func call(module: String, method: String, param: [String: Any]) async throws -> JSONValue {
        let account = await MusicAccountStore.shared.account(for: .qq)
        var comm: [String: Any] = ["ct": 11, "cv": "1003006", "uin": account?.userID ?? "0"]
        if let account {
            let key = account.cookies["qqmusic_key"] ?? account.cookies["qm_keyst"] ?? ""
            comm["g_tk"] = Self.gtk(account)
            comm["g_tk_new_20200303"] = Self.gtk(account)
            comm["authst"] = key
        }
        let body: [String: Any] = ["comm": comm, "req": ["module": module, "method": method, "param": param]]
        var headers = ["Referer": "https://y.qq.com/", "Content-Type": "application/json"]
        if let cookie = account?.cookieHeader { headers["Cookie"] = cookie }
        var request = MusicHTTP.request(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!, timeout: Self.timeout,
                                        headers: headers)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let json = try await MusicHTTP.json(transport, request, timeout: Self.timeout)
        let code = json[path: "req", "code"]?.int ?? json["code"]?.int
        guard code == 0 else { throw MusicProviderError.invalidResponse("QQ \(method) code \(code.map(String.init) ?? "-")") }
        return json
    }

    static func parseCollections(_ json: JSONValue, kind: MusicCollection.Kind) -> [MusicCollection] {
        let body = json[path: "req", "data", "body"]
        switch kind {
        case .album:
            return (body?["item_album"]?.array ?? []).compactMap { album in
                guard let mid = album["albummid"]?.string ?? album["albumMID"]?.string, !mid.isEmpty,
                      let name = album["name"]?.string ?? album["albumName"]?.string else { return nil }
                let singers = (album["singer_list"]?.array ?? []).compactMap { $0["name"]?.string }
                return MusicCollection(kind: .album, platform: .qq, collectionID: mid, title: MusicText.plain(name),
                                       subtitle: singers.isEmpty ? album["singer"]?.string.map(MusicText.plain) : singers.joined(separator: " / "),
                                       artwork: URL(string: "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(mid).jpg"),
                                       trackCount: album["song_num"]?.int, year: album["publish_date"]?.string.map { String($0.prefix(4)) })
            }
        case .playlist:
            return (body?["item_songlist"]?.array ?? []).compactMap { list in
                guard let id = list["dissid"]?.string, !id.isEmpty, let name = list["dissname"]?.string else { return nil }
                return MusicCollection(kind: .playlist, platform: .qq, collectionID: id, title: MusicText.plain(name),
                                       subtitle: list["nickname"]?.string.map(MusicText.plain),
                                       artwork: (list["logo"]?.string ?? list["imgurl"]?.string).flatMap(URL.init(string:)),
                                       trackCount: list["songnum"]?.int ?? list["song_count"]?.int)
            }
        }
    }

    static func parseAlbum(_ json: JSONValue) -> ([MusicTrack], Int) {
        let data = json[path: "req", "data"]
        let songs = (data?["songList"]?.array ?? []).compactMap { $0["songInfo"].flatMap(track) }
        return (songs, data?["totalNum"]?.int ?? songs.count)
    }

    static func parsePlaylist(_ json: JSONValue) -> [MusicTrack] {
        (json[path: "req", "data", "songlist"]?.array ?? []).compactMap(track)
    }

    /// The local ID of the signed-in account's liked-songs directory. QQ's own dirid 201 is a
    /// directory rather than a playlist ID, so the pseudo ID never collides with a real one.
    static let likedSongsID = "-201"

    /// The playlist a `uniform_get_Dissinfo` answer describes, for importing one by its link. nil when
    /// the ID names nothing: QQ answers code 0 with an empty shell for some deleted or private lists.
    static func playlistDetail(_ json: JSONValue) -> MusicCollection? {
        guard let info = json[path: "req", "data", "dirinfo"],
              let name = info["dissname"]?.string.map(MusicText.plain), !name.isEmpty else { return nil }
        let id = info["dissid"]?.string ?? info["disstid"]?.string ?? info["id"]?.string
        guard let id, !id.isEmpty, id != "0" else { return nil }
        return MusicCollection(kind: .playlist, platform: .qq, collectionID: id, title: name,
                               subtitle: info["nickname"]?.string.map(MusicText.plain),
                               artwork: (info["logo"]?.string ?? info["picurl"]?.string).flatMap(URL.init(string:)),
                               trackCount: info["songnum"]?.int ?? info["song_count"]?.int)
    }
}
