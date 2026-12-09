import Foundation
import Testing
@testable import TVCore

/// Answers requests from a closure.
private final class FakeTransport: MusicTransport, @unchecked Sendable {
    let handler: @Sendable (URLRequest) async throws -> MusicHTTPResponse
    init(_ handler: @escaping @Sendable (URLRequest) async throws -> MusicHTTPResponse) { self.handler = handler }
    func send(_ request: URLRequest, limit: Int) async throws -> MusicHTTPResponse { try await handler(request) }
}

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func httpResponse(_ url: URL, status: Int = 200, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
}

/// Request capture for scan-login tests, whose perform closure is `@Sendable`.
private final class AuthRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []
    func append(_ request: URLRequest) {
        lock.lock()
        storage.append(request)
        lock.unlock()
    }
    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

// MARK: - Link parsing

@Test func neteasePlaylistLinks() {
    let expected = MusicPlaylistLinkParse.reference(MusicPlaylistReference(platform: .netease, id: "24381616"))
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/playlist?id=24381616") == expected)
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/m/playlist?id=24381616") == expected)
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/playlist?id=24381616&uct2=abc&userid=1") == expected)
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/#/playlist?id=24381616") == expected)
    #expect(MusicPlaylistLinkParser.parse("分享网易云音乐歌单《温柔日系》 https://music.163.com/playlist?id=24381616&uct2=abc 一起来听") == expected)
    #expect(MusicPlaylistLinkParser.parse("http://music.163.com/playlist?id=24381616") == expected)
}

@Test func qqPlaylistLinks() {
    let expected = MusicPlaylistLinkParse.reference(MusicPlaylistReference(platform: .qq, id: "1234567"))
    #expect(MusicPlaylistLinkParser.parse("https://y.qq.com/n/ryqq/playlist/1234567") == expected)
    #expect(MusicPlaylistLinkParser.parse("https://i.y.qq.com/n2/m/share/details/taoge.html?id=1234567") == expected)
    #expect(MusicPlaylistLinkParser.parse("https://i.y.qq.com/n2/m/share/details/taoge.html?hostUin=abc&id=1234567&ADTAG=share") == expected)
    #expect(MusicPlaylistLinkParser.parse("快来看看这个歌单 https://y.qq.com/n/ryqq/playlist/1234567 超好听") == expected)
}

@Test func shortLinksAskForResolution() {
    guard case .resolve(let url) = MusicPlaylistLinkParser.parse("https://163cn.tv/AbCdEf") else {
        Issue.record("163cn.tv should need resolving"); return
    }
    #expect(url.host == "163cn.tv")
    guard case .resolve = MusicPlaylistLinkParser.parse("分享个歌单 https://c6.y.qq.com/base/fcgi-bin/u?__=xAbC 快来") else {
        Issue.record("c6.y.qq.com should need resolving"); return
    }
}

@Test func nonPlaylistLinksAreRejected() {
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/album?id=1") == .failure(.unsupportedKind))
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/song?id=1") == .failure(.unsupportedKind))
    #expect(MusicPlaylistLinkParser.parse("https://y.qq.com/n/ryqq/albumDetail/000abc") == .failure(.unsupportedKind))
    #expect(MusicPlaylistLinkParser.parse("https://y.qq.com/n/ryqq/songDetail/001") == .failure(.unsupportedKind))
}

@Test func garbageIsNotALink() {
    #expect(MusicPlaylistLinkParser.parse("") == .failure(.notALink))
    #expect(MusicPlaylistLinkParser.parse("随便一段没有链接的话") == .failure(.notALink))
    #expect(MusicPlaylistLinkParser.parse("https://example.com/playlist?id=1") == .failure(.notALink))
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/playlist") == .failure(.unsupportedKind))
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/playlist?id=abc") == .failure(.unsupportedKind))
}

@Test func trailingPunctuationIsNotPartOfTheLink() {
    #expect(MusicPlaylistLinkParser.parse("看这个：https://music.163.com/playlist?id=24381616。")
        == .reference(MusicPlaylistReference(platform: .netease, id: "24381616")))
    #expect(MusicPlaylistLinkParser.parse("https://music.163.com/playlist?id=24381616).")
        == .reference(MusicPlaylistReference(platform: .netease, id: "24381616")))
}

// MARK: - Detail parsing

@Test func neteasePlaylistDetail() throws {
    let detail = try json(#"{"code":200,"playlist":{"id":24381616,"name":"温柔日系","trackCount":42,"coverImgUrl":"http://p1.music.126.net/x.jpg?imageView=1&watermark","creator":{"nickname":"云音乐"}}}"#)
    let collection = try #require(NeteaseMusicCatalog.playlistDetail(detail))
    #expect(collection.platform == .netease && collection.kind == .playlist)
    #expect(collection.collectionID == "24381616" && collection.title == "温柔日系")
    #expect(collection.subtitle == "云音乐" && collection.trackCount == 42)
    #expect(collection.artwork?.absoluteString.hasSuffix("?param=300y300") == true)
}

@Test func neteaseMissingPlaylistParsesAsNothing() throws {
    #expect(NeteaseMusicCatalog.playlistDetail(try json(#"{"code":200,"playlist":null}"#)) == nil)
    #expect(NeteaseMusicCatalog.playlistDetail(try json(#"{"code":404}"#)) == nil)
}

@Test func qqPlaylistDetail() throws {
    let detail = try json(#"{"code":0,"req":{"code":0,"data":{"dirinfo":{"dissid":1234567,"dissname":"华语经典","nickname":"小编","logo":"http://p.qpic.cn/x.jpg","songnum":66}}}}"#)
    let collection = try #require(QQMusicCatalog.playlistDetail(detail))
    #expect(collection.platform == .qq && collection.kind == .playlist)
    #expect(collection.collectionID == "1234567" && collection.title == "华语经典")
    #expect(collection.subtitle == "小编" && collection.trackCount == 66)
    #expect(collection.artwork?.absoluteString == "http://p.qpic.cn/x.jpg")
}

@Test func qqEmptyShellParsesAsNothing() throws {
    #expect(QQMusicCatalog.playlistDetail(try json(#"{"code":0,"req":{"code":0,"data":{"dirinfo":{"dissid":0,"dissname":""}}}}"#)) == nil)
    #expect(QQMusicCatalog.playlistDetail(try json(#"{"code":0,"req":{"code":0,"data":{}}}"#)) == nil)
}

// MARK: - Import flow

@Test func importFollowsAShortLink() async throws {
    let neteaseDetail = #"{"code":200,"playlist":{"id":24381616,"name":"温柔日系","trackCount":42,"coverImgUrl":"http://p1/x.jpg","creator":{"nickname":"云音乐"}}}"#
    let transport = FakeTransport { request in
        let url = request.url!
        if url.host == "163cn.tv" {
            return MusicHTTPResponse(status: 200, body: Data(), url: URL(string: "https://music.163.com/playlist?id=24381616"))
        }
        if url.host == "music.163.com" {
            return MusicHTTPResponse(status: 200, body: Data(neteaseDetail.utf8))
        }
        return MusicHTTPResponse(status: 404, body: Data())
    }
    let collection = try await MusicPlaylistImporter(transport: transport).import("分享 https://163cn.tv/AbCdEf")
    #expect(collection.platform == .netease && collection.collectionID == "24381616" && collection.title == "温柔日系")
}

@Test func importQQPlaylist() async throws {
    let qqDetail = #"{"code":0,"req":{"code":0,"data":{"dirinfo":{"dissid":1234567,"dissname":"华语经典","songnum":66}}}}"#
    let transport = FakeTransport { request in
        #expect(request.url!.host == "u.y.qq.com")
        return MusicHTTPResponse(status: 200, body: Data(qqDetail.utf8))
    }
    let collection = try await MusicPlaylistImporter(transport: transport).import("https://y.qq.com/n/ryqq/playlist/1234567")
    #expect(collection.platform == .qq && collection.collectionID == "1234567")
}

@Test func aMissingPlaylistSaysSo() async throws {
    let transport = FakeTransport { _ in
        MusicHTTPResponse(status: 200, body: Data(#"{"code":200,"playlist":null}"#.utf8))
    }
    await #expect(throws: MusicImportError.notFound) {
        try await MusicPlaylistImporter(transport: transport).import("https://music.163.com/playlist?id=9")
    }
}

@Test func aServiceDownSaysUnreachable() async throws {
    let transport = FakeTransport { _ in throw URLError(.notConnectedToInternet) }
    await #expect(throws: MusicImportError.unreachable) {
        try await MusicPlaylistImporter(transport: transport).import("https://music.163.com/playlist?id=24381616")
    }
}

@Test func aRefusalReadsAsNotFound() async throws {
    let transport = FakeTransport { _ in
        MusicHTTPResponse(status: 200, body: Data(#"{"code":-460}"#.utf8))
    }
    await #expect(throws: MusicImportError.notFound) {
        try await MusicPlaylistImporter(transport: transport).import("https://music.163.com/playlist?id=24381616")
    }
}

// MARK: - Favorites

@MainActor @Test func favoritesAddNeverRemoves() {
    let favorites = Favorites(defaults: UserDefaults(suiteName: "test-import-\(UUID())")!)
    let collection = MusicCollection(kind: .playlist, platform: .netease, collectionID: "1", title: "歌单")
    favorites.add(collection)
    #expect(favorites.musicCollections.count == 1)
    favorites.add(collection)
    #expect(favorites.musicCollections.count == 1)
    let other = MusicCollection(kind: .playlist, platform: .qq, collectionID: "2", title: "另一个")
    favorites.add(other)
    #expect(favorites.musicCollections.count == 2 && favorites.musicCollections[0].id == other.id)
}

@Test func qqPTUIParsing() {
    let parsed = QQMusicQRLogin.parsePTUI("ptuiCB('0','0','https://ssl.ptlogin2.qq.com/check_sig?x=1','0','','小明')")
    #expect(parsed.code == "0" && parsed.url?.hasPrefix("https://ssl.ptlogin2.qq.com/check_sig") == true)
    #expect(QQMusicQRLogin.parsePTUI("ptuiCB('66','0','','0','二维码未失效。','')").code == "66")
    #expect(QQMusicQRLogin.parsePTUI("ptuiCB('67','0','','0','已扫描','')").url == nil)
}

@Test func qqHashMatchesTheWebPlayer() {
    // The classic QQ gtk test vector: hash5381 of an empty key is 5381.
    #expect(QQHash.gtk("") == 5381)
    #expect(QQHash.gtk("abc") == 193485963)
    #expect(QQHash.hash33("test") == 4282592)
}

@Test func qqDissRowsParse() throws {
    let legacy = try json(#"{"dissid":"7757517841","dissname":"跑步歌单","song_cnt":12,"logo":"http://x.jpg"}"#)
    let collection = try #require(QQMusicCatalog.qqDiss(legacy))
    #expect(collection.collectionID == "7757517841" && collection.title == "跑步歌单" && collection.trackCount == 12)
    // The liked-songs directory maps onto the pseudo playlist -201.
    let liked = try #require(QQMusicCatalog.qqDiss(try json(#"{"dirid":201,"dirName":"我喜欢","songNum":5}"#)))
    #expect(liked.collectionID == "-201")
    // A plain directory without a real playlist ID can't open.
    #expect(QQMusicCatalog.qqDiss(try json(#"{"dirid":33,"dirName":"默认收藏"}"#)) == nil)
}

@Test func neteaseEAPIKnownAnswer() {
    // Verified against the public eapi protocol: AES-128-ECB over the path, payload and digest.
    #expect(NeteaseCrypto.md5("nobody/api/testuse{}md5forencrypt") == "c1dd4daa38f3cefe4225a83266b65a9d")
    #expect(NeteaseCrypto.eapi(apiPath: "/api/test", payload: Data("{}".utf8)) == "4DC723619A991588865191FD2F319BAD89A665F3FF2B75B10678911D4E9910E4690E5F68E0095E53773148F1312770C2786A0951D5B32887C8AE362CEF057841F3A83A42DA35956C149F335E924490D4")
}

@Test func qqScanLoginFinishesThroughOAuth() async throws {
    let log = AuthRequestLog()
    let perform: MusicAuthPerform = { request in
        log.append(request)
        let url = request.url!
        switch (url.host ?? "", url.path) {
        case ("xui.ptlogin2.qq.com", _):
            return (Data(), httpResponse(url, headers: ["Set-Cookie": "pt_login_sig=login-sig; Path=/; Domain=.ptlogin2.qq.com"]))
        case ("ssl.ptlogin2.qq.com", "/ptqrshow"):
            return (Data("png".utf8), httpResponse(url, headers: ["Set-Cookie": "qrsig=qr-sig; Path=/; Domain=.ptlogin2.qq.com"]))
        case ("ssl.ptlogin2.qq.com", "/ptqrlogin"):
            let callback = #"ptuiCB('0','0','https://ssl.ptlogin2.qq.com/check_sig?uin=123456&service=ptqrlogin&ptsigx=sigx-value&s_url=https%3A%2F%2Fgraph.qq.com%2Foauth2.0%2Flogin_jump','0','','小q')"#
            return (Data(callback.utf8), httpResponse(url))
        case ("ssl.ptlogin2.graph.qq.com", "/check_sig"):
            return (Data(), httpResponse(url, status: 302, headers: ["Set-Cookie": "p_skey=oauth-key; Path=/; Domain=.graph.qq.com"]))
        case ("graph.qq.com", "/oauth2.0/authorize"):
            let location = "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https%3A%2F%2Fy.qq.com%2F&code=oauth-code&state=state"
            return (Data(), httpResponse(url, status: 302, headers: ["Location": location]))
        case ("u.y.qq.com", "/cgi-bin/musicu.fcg"):
            let body = #"{"code":0,"req_0":{"code":0,"data":{"musicid":123456,"musickey":"music-key","encryptUin":"enc-uin"}}}"#
            return (Data(body.utf8), httpResponse(url))
        default:
            throw URLError(.badURL)
        }
    }
    let flow = QQMusicQRLogin(perform: perform)
    _ = try await flow.start()
    let state = try await flow.poll()
    guard case .success(let account) = state else {
        Issue.record("expected scan success, got \(state)")
        return
    }
    #expect(account.platform == .qq && account.userID == "123456")
    #expect(account.cookies["qqmusic_key"] == "music-key" && account.cookies["qm_keyst"] == "music-key")
    #expect(account.extra["encryptUin"] == "enc-uin")

    let authorize = try #require(log.requests.first { $0.url?.host == "graph.qq.com" })
    #expect(authorize.httpMethod == "POST")
    #expect(authorize.value(forHTTPHeaderField: "Cookie")?.contains("p_skey=oauth-key") == true)
    let authorizeBody = String(data: authorize.httpBody ?? Data(), encoding: .utf8) ?? ""
    #expect(authorizeBody.contains("response_type=code") && authorizeBody.contains("g_tk="))

    let login = try #require(log.requests.first { $0.url?.host == "u.y.qq.com" })
    let loginBody = String(data: login.httpBody ?? Data(), encoding: .utf8) ?? ""
    #expect(loginBody.contains("QQConnectLogin.LoginServer") && loginBody.contains("oauth-code"))
}

@Test func qqUserPlaylistsUseTheAccountSession() async throws {
    let log = AuthRequestLog()
    let perform: MusicAuthPerform = { request in
        log.append(request)
        let url = request.url!
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        let created = body.contains("\"order\":1")
        let rows = created
            ? #"[{"dissid":123,"dissname":"创建的歌单","song_cnt":4}]"#
            : #"[]"#
        let answer = #"{"code":0,"req_1":{"code":0,"data":{"v_playlist":ROWS}}}"#.replacingOccurrences(of: "ROWS", with: rows)
        return (Data(answer.utf8), httpResponse(url))
    }
    let account = MusicAccount(platform: .qq, userID: "123456", nickname: "小q", cookies: [
        "uin": "123456", "qqmusic_key": "music-key", "qm_keyst": "music-key", "tmeLoginType": "2",
    ])
    let playlists = try await QQMusicCatalog.userPlaylists(account: account, perform: perform)
    #expect(playlists.map(\.collectionID) == ["-201", "123"])
    #expect(playlists[1].title == "创建的歌单" && playlists[1].trackCount == 4)

    let first = try #require(log.requests.first)
    #expect(first.value(forHTTPHeaderField: "Cookie")?.contains("qqmusic_key=music-key") == true)
    let body = String(data: first.httpBody ?? Data(), encoding: .utf8) ?? ""
    #expect(body.contains("\"authst\":\"music-key\""))
    #expect(body.contains("\"g_tk_new_20200303\""))
}

@Test func qqUserPlaylistsSurfaceAnExpiredLogin() async {
    let perform: MusicAuthPerform = { request in
        (Data(#"{"code":0,"req_1":{"code":1000,"data":{}}}"#.utf8), httpResponse(request.url!))
    }
    let account = MusicAccount(platform: .qq, userID: "123456", nickname: "", cookies: ["qqmusic_key": "music-key"])
    await #expect(throws: MusicProviderError.invalidResponse("qq user/playlist: 1000")) {
        try await QQMusicCatalog.userPlaylists(account: account, perform: perform)
    }
}

@Test func neteaseScanLoginHarvestsCookies() async throws {
    let log = AuthRequestLog()
    let perform: MusicAuthPerform = { request in
        log.append(request)
        let url = request.url!
        switch url.path {
        case "/eapi/login/qrcode/unikey":
            return (Data(#"{"unikey":"scan-key"}"#.utf8), httpResponse(url))
        case "/eapi/login/qrcode/client/login":
            let cookies = "MUSIC_U=music-u; Path=/; Domain=.music.163.com, __csrf=csrf-token; Path=/; Domain=.music.163.com"
            return (Data(#"{"code":803}"#.utf8), httpResponse(url, headers: ["Set-Cookie": cookies]))
        case "/eapi/user/account":
            return (Data(#"{"code":200,"account":{"id":42},"profile":{"nickname":"小云","avatarUrl":"https://p.example/a.jpg"}}"#.utf8), httpResponse(url))
        default:
            throw URLError(.badURL)
        }
    }
    let flow = NeteaseQRLogin(perform: perform, deviceID: String(repeating: "a", count: 52))
    _ = try await flow.start()
    let state = try await flow.poll()
    guard case .success(let account) = state else {
        Issue.record("expected scan success, got \(state)")
        return
    }
    #expect(account.platform == .netease && account.userID == "42" && account.nickname == "小云")
    #expect(account.cookies["MUSIC_U"] == "music-u" && account.cookies["__csrf"] == "csrf-token")
    let accountRequest = try #require(log.requests.first { $0.url?.path == "/eapi/user/account" })
    let cookie = accountRequest.value(forHTTPHeaderField: "Cookie") ?? ""
    #expect(cookie.contains("MUSIC_U=music-u") && cookie.contains("__csrf=csrf-token"))
    #expect(cookie.contains("deviceId="))
}

@Test func neteaseUserPlaylistsUseCookies() async throws {
    let log = AuthRequestLog()
    let perform: MusicAuthPerform = { request in
        log.append(request)
        let body = #"{"code":200,"playlist":[{"id":99,"name":"我喜欢的音乐","trackCount":8,"coverImgUrl":"https://p.example/c.jpg?x=1","creator":{"nickname":"小云"}}]}"#
        return (Data(body.utf8), httpResponse(request.url!))
    }
    let account = MusicAccount(platform: .netease, userID: "42", nickname: "小云", cookies: ["MUSIC_U": "music-u", "NMTID": "nmtid"])
    let playlists = try await NeteaseMusicCatalog.userPlaylists(account: account, perform: perform)
    #expect(playlists.map(\.collectionID) == ["99"])
    #expect(playlists.first?.title == "我喜欢的音乐" && playlists.first?.trackCount == 8)
    let cookie = try #require(log.requests.first?.value(forHTTPHeaderField: "Cookie"))
    #expect(cookie.contains("MUSIC_U=music-u") && cookie.contains("NMTID=nmtid"))
    #expect(cookie.contains("deviceId="))
}

@Test func neteaseRefreshLoginMergesRenewedCookies() async throws {
    let perform: MusicAuthPerform = { request in
        #expect(request.url?.path == "/eapi/login/refresh")
        return (Data(#"{"code":200}"#.utf8), httpResponse(request.url!, headers: ["Set-Cookie": "MUSIC_U=new-music-u; Path=/; Domain=.music.163.com"]))
    }
    let account = MusicAccount(platform: .netease, userID: "42", nickname: "小云", cookies: ["MUSIC_U": "old-music-u", "NMTID": "nmtid"])
    let refreshed = await NeteaseMusicCatalog.refreshLogin(account: account, perform: perform)
    #expect(refreshed.cookies["MUSIC_U"] == "new-music-u")
    #expect(refreshed.cookies["NMTID"] == "nmtid")
}

@Test func musicAccountDecodesSavedAccountsWithoutExtra() throws {
    let data = Data(#"{"platform":"qq","userID":"123","nickname":"小q","cookies":{"uin":"123"}}"#.utf8)
    let account = try JSONDecoder().decode(MusicAccount.self, from: data)
    #expect(account.extra.isEmpty)
}
