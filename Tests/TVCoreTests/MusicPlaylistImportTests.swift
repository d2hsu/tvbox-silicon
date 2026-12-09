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
