import Foundation

/// QQ's login hashes: the same Java-style multiply-33 hash under two names. `hash33` signs the
/// QR token, `gtk` (a.k.a. hash5381) signs requests with the session key.
enum QQHash {
    static func hash33(_ text: String) -> Int {
        var hash = 0
        for byte in text.utf8 { hash = (hash << 5) &+ Int(byte) &+ hash }
        return hash & 0x7fffffff
    }

    static func gtk(_ key: String) -> Int {
        var hash = 5381
        for byte in key.utf8 { hash = (hash &+ (hash << 5) &+ Int(byte)) & 0x7fffffff }
        return hash
    }
}

/// One cookie as the scan-login handshake carries it, domain and path included: graph.qq.com and
/// y.qq.com both plant a `p_skey`, and only the right one signs each leg.
private struct QQHandshakeCookie {
    var name: String
    var value: String
    var domain: String
}

/// Signing in to QQ Music by scanning: ptqrshow for the code, ptqrlogin polls, check_sig plants
/// the session cookies, the graph.qq.com OAuth dance exchanges them, musicu's QQLogin finishes.
/// Mirrors the flow the official web player runs, as Coda (GPL-3.0) documents it.
public final class QQMusicQRLogin: MusicQRLoginFlow, @unchecked Sendable {
    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"

    let perform: MusicAuthPerform
    private var qrsig = ""
    private var cookies: [QQHandshakeCookie] = []

    public init(perform: @escaping MusicAuthPerform) { self.perform = perform }

    /// The default flow's networking. Redirects must not be followed: the check_sig chain's
    /// cookies are the point of each hop.
    public static func live() -> QQMusicQRLogin {
        final class NoRedirects: NSObject, URLSessionTaskDelegate {
            func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
        }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        return QQMusicQRLogin(perform: { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw MusicProviderError.invalidResponse("not HTTP") }
            return (data, http)
        })
    }

    public func start() async throws -> MusicQRCode {
        qrsig = ""
        cookies = []
        // The login page hands out pt_login_sig, which ptqrlogin must echo back; without it QQ
        // can report a confirmed scan as expired.
        if let xlogin = URL(string: "https://xui.ptlogin2.qq.com/cgi-bin/xlogin?appid=716027609&daid=383&style=33&login_text=%E7%99%BB%E5%BD%95&hide_title_bar=1&hide_border=1&target=self&s_url=https%3A%2F%2Fgraph.qq.com%2Foauth2.0%2Flogin_jump&pt_3rd_aid=100497308&theme=2&verify_theme=") {
            var page = URLRequest(url: xlogin)
            page.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            if let (_, response) = try? await perform(page) { collect(response) }
        }
        var comps = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrshow")!
        comps.queryItems = [
            URLQueryItem(name: "appid", value: "716027609"), URLQueryItem(name: "e", value: "2"),
            URLQueryItem(name: "l", value: "M"), URLQueryItem(name: "s", value: "3"),
            URLQueryItem(name: "d", value: "72"), URLQueryItem(name: "v", value: "4"),
            URLQueryItem(name: "t", value: String(format: "%.6f", Double.random(in: 0...1))),
            URLQueryItem(name: "daid", value: "383"), URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
        ]
        var request = URLRequest(url: comps.url!)
        request.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await perform(request)
        collect(response)
        guard let qr = value(named: "qrsig"), !qr.isEmpty else { throw MusicProviderError.invalidResponse("no qrsig") }
        qrsig = qr
        return MusicQRCode(png: data)
    }

    /// One poll: 66 waiting, 67 scanned, 65/68 expired, 0 confirmed.
    public func poll() async throws -> MusicQRState {
        guard !qrsig.isEmpty else { return .expired }
        var comps = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrlogin")!
        comps.queryItems = [
            URLQueryItem(name: "u1", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "ptqrtoken", value: "\(QQHash.hash33(qrsig))"),
            URLQueryItem(name: "ptredirect", value: "0"), URLQueryItem(name: "h", value: "1"),
            URLQueryItem(name: "t", value: "1"), URLQueryItem(name: "g", value: "1"),
            URLQueryItem(name: "from_ui", value: "1"), URLQueryItem(name: "ptlang", value: "2052"),
            URLQueryItem(name: "action", value: "0-0-\(Int(Date().timeIntervalSince1970 * 1000))"),
            URLQueryItem(name: "js_ver", value: "22080914"), URLQueryItem(name: "js_type", value: "1"),
            URLQueryItem(name: "login_sig", value: value(named: "pt_login_sig") ?? ""),
            URLQueryItem(name: "pt_uistyle", value: "40"), URLQueryItem(name: "aid", value: "716027609"),
            URLQueryItem(name: "daid", value: "383"), URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
            URLQueryItem(name: "o1vId", value: "49283d5cbb01a744d46314da4608d929"),
        ]
        var request = URLRequest(url: comps.url!)
        request.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        var pollCookie = "qrsig=\(qrsig)"
        if let sig = value(named: "pt_login_sig") { pollCookie += "; pt_login_sig=\(sig)" }
        request.setValue(pollCookie, forHTTPHeaderField: "Cookie")
        let (data, response) = try await perform(request)
        collect(response)
        guard let text = String(data: data, encoding: .utf8) else { return .failed(L10n.text("QQ Music sign-in didn't answer; try again.")) }
        let parsed = Self.parsePTUI(text)
        switch parsed.code {
        case "0":
            guard let url = parsed.url else { return .failed(L10n.text("Sign-in didn't finish; scan the code again.")) }
            return try await finish(redirect: url, nickname: parsed.nickname)
        case "65", "68": return .expired
        case "67": return .scanned(nil)
        default: return .waiting
        }
    }

    /// The confirmation dance: follow the check_sig chain harvesting cookies, trade them at the
    /// graph OAuth endpoint, finish at musicu. What survives in `cookies` is the account.
    private func finish(redirect: String, nickname: String?) async throws -> MusicQRState {
        var current = redirect
        for _ in 0..<6 {
            guard let url = URL(string: current), isQQHost(url) else { return .failed(L10n.text("Sign-in didn't finish; scan the code again.")) }
            var request = URLRequest(url: url)
            request.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
            request.setValue(cookieHeader(for: url), forHTTPHeaderField: "Cookie")
            let (_, response) = try await perform(request)
            collect(response)
            guard response.statusCode < 400 else { return .failed(L10n.text("Sign-in didn't finish; scan the code again.")) }
            guard (300...399).contains(response.statusCode),
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: url)?.absoluteURL else { break }
            current = next.absoluteString
        }
        // The uin cookies are zero-padded with a leading "o", as in "o0001234567".
        func numericUin(_ raw: String?) -> String? {
            guard let digits = raw?.drop(while: { $0 == "o" || $0 == "O" }).drop(while: { $0 == "0" }), !digits.isEmpty else { return nil }
            return String(digits)
        }
        guard let uin = numericUin(value(named: "uin")) ?? numericUin(value(named: "p_uin")) ?? numericUin(value(named: "pt2gguin")) else {
            return .failed(L10n.text("Sign-in didn't finish; scan the code again."))
        }
        // Flatten: later cookies of a name win, the y.qq.com p_skey over the graph one as the
        // account's requests sign with it.
        var flat: [String: String] = [:]
        for cookie in cookies { flat[cookie.name] = cookie.value }
        let account = MusicAccount(platform: .qq, userID: uin, nickname: nickname ?? "", cookies: flat)
        return .success(account)
    }

    /// ptuiCB('code','0','url','0','message','nickname'): the fields between the quotes.
    static func parsePTUI(_ text: String) -> (code: String, url: String?, nickname: String?) {
        let fields = text.split(separator: ",").map { field -> String in
            var part = field
            if part.hasPrefix("ptuiCB(") { part = part.dropFirst("ptuiCB(".count)[...] }
            return part.trimmingCharacters(in: CharacterSet(charactersIn: "' ;)"))
        }
        let code = fields.first ?? ""
        let url = fields.count > 2 && fields[2].hasPrefix("http") ? fields[2] : nil
        let nickname = fields.count > 5 && !fields[5].isEmpty ? fields[5] : nil
        return (code, url, nickname)
    }

    private func isQQHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "qq.com" || host.hasSuffix(".qq.com")
    }

    private func value(named name: String) -> String? { cookies.last(where: { $0.name == name })?.value }

    private func cookieHeader(for url: URL) -> String {
        guard let host = url.host?.lowercased() else { return "" }
        return cookies.filter { host == $0.domain || host.hasSuffix("." + $0.domain) || $0.domain.hasSuffix(host) || host.hasSuffix($0.domain) }
            .map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private func collect(_ response: HTTPURLResponse) {
        guard let fields = response.allHeaderFields as? [String: String], let url = response.url else { return }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain }
            cookies.append(QQHandshakeCookie(name: cookie.name, value: cookie.value, domain: cookie.domain))
        }
    }
}

extension QQMusicCatalog {
    /// The gtk every signed QQ request carries, from the account's session key.
    static func gtk(_ account: MusicAccount) -> Int {
        QQHash.gtk(account.cookies["p_skey"] ?? account.cookies["skey"] ?? "")
    }

    /// The account's playlists: the musicu GetUserPlaylist answers created (order 1) and
    /// collected (order 2); the liked-songs pseudo playlist (-201) always leads, since the APIs
    /// often omit it. Falls back to the legacy fcg endpoints when musicu answers empty.
    public static func userPlaylists(account: MusicAccount, perform: @escaping MusicAuthPerform = liveMusicAuthPerform) async throws -> [MusicCollection] {
        var seen = Set<String>()
        var result: [MusicCollection] = []
        func append(_ item: JSONValue, owned: Bool) {
            guard var collection = qqDiss(item) else { return }
            guard !seen.contains(collection.collectionID) else { return }
            seen.insert(collection.collectionID)
            if owned { collection.subtitle = collection.subtitle ?? account.nickname }
            result.append(collection)
        }

        let cookie = account.cookieHeader
        for order in [1, 2] {
            let payload: [String: Any] = [
                "comm": ["ct": 24, "cv": 0, "uin": Int(account.userID) ?? 0, "g_tk": gtk(account), "platform": "yqq"],
                "req_1": [
                    "module": "music.musichallSong.PlayListDataServer", "method": "GetUserPlaylist",
                    "param": ["uin": Int(account.userID) ?? 0, "sin": 0, "size": 200, "order": order],
                ],
            ]
            if let json = try? await musicuJSON(payload, cookie: cookie, perform: perform) {
                for item in qqPlaylistArray(json) { append(item, owned: order != 2) }
            }
        }

        // Legacy fallbacks: some accounts only answer these.
        if result.isEmpty {
            if let created = try? await getJSON("https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?hostUin=0&hostuin=\(account.userID)&sin=0&size=200&g_tk=\(gtk(account))&loginUin=\(account.userID)&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0", cookie: cookie, perform: perform) {
                for item in (created[path: "data", "disslist"]?.array ?? created["disslist"]?.array ?? []) { append(item, owned: true) }
            }
            if let collected = try? await getJSON("https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid=\(account.userID)&reqtype=3&sin=0&ein=80&g_tk=\(gtk(account))", cookie: cookie, perform: perform) {
                for item in (collected[path: "data", "cdlist"]?.array ?? collected["cdlist"]?.array ?? []) { append(item, owned: false) }
            }
        }

        let liked = MusicCollection(kind: .playlist, platform: .qq, collectionID: "-201",
                                    title: L10n.text("Liked Songs"), subtitle: account.nickname,
                                    artwork: URL(string: "https://y.gtimg.cn/mediastyle/global/img/cover_like.png"))
        if !seen.contains("-201") { result.insert(liked, at: 0) }
        return result
    }

    /// POST a musicu call with the account's cookie; nil when the transport or the server fails.
    static func musicuJSON(_ payload: [String: Any], cookie: String, perform: MusicAuthPerform) async throws -> JSONValue? {
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await perform(request)
        guard (200..<300).contains(response.statusCode) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func getJSON(_ urlString: String, cookie: String, perform: MusicAuthPerform) async throws -> JSONValue? {
        var request = URLRequest(url: URL(string: urlString)!)
        request.setValue("https://y.qq.com/portal/profile.html", forHTTPHeaderField: "Referer")
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, response) = try await perform(request)
        guard (200..<300).contains(response.statusCode) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// A playlist row, tolerating the field naming of both the modern and the legacy endpoints.
    static func qqDiss(_ item: JSONValue) -> MusicCollection? {
        let name = ((item["dirName"] ?? item["diss_name"] ?? item["dissname"] ?? item["name"] ?? item["title"] ?? item["dissName"])?.string ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let dirid = item["dirid"]?.int ?? item["dirId"]?.int ?? 0
        let dissid = item["dissid"]?.int ?? item["diss_id"]?.int ?? item["dissId"]?.int ?? 0
        let tid = item["tid"]?.int ?? 0
        // The liked-songs directory answers with dirid 201 and no real playlist ID: the pseudo one.
        if dirid == 201 || (dissid == 0 && tid == 0 && ["我喜欢", "我的喜欢", "喜欢的音乐"].contains(name)) {
            return MusicCollection(kind: .playlist, platform: .qq, collectionID: "-201", title: name,
                                   artwork: URL(string: "https://y.gtimg.cn/mediastyle/global/img/cover_like.png"),
                                   trackCount: item["songNum"]?.int ?? item["song_cnt"]?.int ?? item["songnum"]?.int ?? item["total_song_num"]?.int)
        }
        // A directory row without a real ID can't open; skip it.
        if dissid == 0 && tid == 0 && dirid > 0 { return nil }
        let id = dissid > 0 ? dissid : (tid > 0 ? tid : (dirid > 0 ? dirid : item["id"]?.int ?? 0))
        guard id > 0 else { return nil }
        let cover = ["diss_cover", "dir_pic_url", "logo", "cover", "cover_url", "imgurl", "picurl"].lazy
            .compactMap { item[$0]?.string }.first.flatMap(URL.init(string:))
        return MusicCollection(kind: .playlist, platform: .qq, collectionID: String(id), title: name, artwork: cover,
                               trackCount: item["songNum"]?.int ?? item["song_cnt"]?.int ?? item["songnum"]?.int ?? item["total_song_num"]?.int ?? item["song_count"]?.int)
    }

    /// The playlist rows of a GetUserPlaylist answer, wherever this deployment put them.
    static func qqPlaylistArray(_ json: JSONValue) -> [JSONValue] {
        json[path: "req_1", "data", "v_playlist"]?.array
            ?? json[path: "req_1", "data", "playlist"]?.array
            ?? json[path: "req_1", "data", "cdlist"]?.array ?? []
    }
}
