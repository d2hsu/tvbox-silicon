import CommonCrypto
import Foundation

/// NetEase Cloud Music's eapi request encryption, as the public protocol documents it
/// (NeteaseCloudMusicApi and others): AES-128-ECB with a fixed key over the path, the payload
/// and an MD5 digest of both, hex-encoded uppercase.
enum NeteaseCrypto {
    private static let eapiKey = "e82ckenh8dichen8"

    /// The `params` form field for an `/eapi/...` call. `apiPath` is the internal path with the
    /// `/api` prefix, as in "/api/login/qrcode/unikey".
    static func eapi(apiPath: String, payload: Data) -> String {
        let text = String(decoding: payload, as: UTF8.self)
        let digest = md5("nobody\(apiPath)use\(text)md5forencrypt")
        let message = "\(apiPath)-36cd479b6b5-\(text)-36cd479b6b5-\(digest)"
        return aes128ECB(Data(message.utf8), key: eapiKey).map { String(format: "%02X", $0) }.joined()
    }

    static func md5(_ text: String) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        Data(text.utf8).withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG($0.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func aes128ECB(_ data: Data, key: String) -> Data {
        let keyData = Data(key.utf8)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = out.count
        var written = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                keyData.withUnsafeBytes { keyPtr in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                            keyPtr.baseAddress, kCCKeySizeAES128, nil, dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, capacity, &written)
                }
            }
        }
        guard status == kCCSuccess else { return Data() }
        return out.prefix(written)
    }
}

/// How an eapi call goes out. Testable in isolation from URLSession.
public typealias MusicAuthPerform = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

/// NetEase Cloud Music account access: the scan login and the account's own playlist list.
/// Cookies are harvested from response headers by hand, so nothing depends on a shared cookie jar.
final class NeteaseAccountSession: @unchecked Sendable {
    /// The mobile app's eapi user agent; the plain one gets risk-controlled answers.
    static let userAgent = "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)"
    static let timeout: TimeInterval = 10

    let perform: MusicAuthPerform
    /// 52 hex digits, stable per device: eapi wants it in every payload's header block.
    let deviceID: String
    private(set) var cookies: [String: String]

    init(perform: @escaping MusicAuthPerform, deviceID: String, cookies: [String: String] = [:]) {
        self.perform = perform; self.deviceID = deviceID; self.cookies = cookies
    }

    /// One encrypted call. `path` without the `/api` prefix, as in "/login/qrcode/unikey".
    @discardableResult
    func eapi(_ path: String, _ payload: [String: Any] = [:]) async throws -> JSONValue {
        var header: [String: String] = [
            "os": "pc", "appver": "3.1.17.204416", "osver": "Microsoft-Windows-10-Professional-build-19045-64bit",
            "deviceId": deviceID, "versioncode": "140", "mobilename": "",
            "buildver": String(Int(Date().timeIntervalSince1970)), "resolution": "1920x1080", "channel": "netease",
            "requestId": String(format: "%lld_%04d", Int64(Date().timeIntervalSince1970 * 1000), Int.random(in: 0...9999)),
            "__csrf": cookies["__csrf"] ?? "",
        ]
        if let musicU = cookies["MUSIC_U"] { header["MUSIC_U"] = musicU }
        if let musicA = cookies["MUSIC_A"] { header["MUSIC_A"] = musicA }
        if let nmtid = cookies["NMTID"] { header["NMTID"] = nmtid }
        var body = payload
        body["header"] = header
        body["e_r"] = false
        let json = try JSONSerialization.data(withJSONObject: body)
        let params = NeteaseCrypto.eapi(apiPath: "/api" + path, payload: json)
        var request = URLRequest(url: URL(string: "https://interface.music.163.com/eapi" + path)!)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.timeout
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var cookieValues = header
        for (name, value) in cookies { cookieValues[name] = value }
        request.setValue(cookieValues.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        request.httpBody = Data("params=\(params)".utf8)
        let (data, response) = try await perform(request)
        harvest(response)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// The cookies a response plants, keeping the ones the account needs.
    private func harvest(_ response: HTTPURLResponse) {
        guard let fields = response.allHeaderFields as? [String: String], let url = response.url else { return }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            cookies[cookie.name] = cookie.value
        }
    }
}

/// Scanning the NetEase app's code to sign in: unikey, the code's URL, the poll until confirmed.
public final class NeteaseQRLogin: MusicQRLoginFlow, @unchecked Sendable {
    let session: NeteaseAccountSession
    private var unikey = ""

    public init(perform: @escaping MusicAuthPerform, deviceID: String = NeteaseDevice.id) {
        session = NeteaseAccountSession(perform: perform, deviceID: deviceID)
    }

    /// The default flow's networking, for the app.
    public static func live() -> NeteaseQRLogin { NeteaseQRLogin(perform: liveMusicAuthPerform) }

    public func start() async throws -> MusicQRCode {
        let json = try await session.eapi("/login/qrcode/unikey", ["type": 3])
        guard let key = json["unikey"]?.string else { throw MusicProviderError.invalidResponse("no unikey") }
        unikey = key
        return MusicQRCode(text: "https://music.163.com/login?codekey=\(key)")
    }

    /// One poll. NetEase answers 800 expired, 801 waiting, 802 scanned, 803 confirmed; the
    /// confirmation's response carries the account cookies.
    public func poll() async throws -> MusicQRState {
        let json = try await session.eapi("/login/qrcode/client/login", ["key": unikey, "type": 3])
        switch json["code"]?.int {
        case 800: return .expired
        case 802: return .scanned(json["nickname"]?.string)
        case 803:
            guard session.cookies["MUSIC_U"] != nil else { return .failed(L10n.text("Sign-in didn't finish; scan the code again.")) }
            return try await finish()
        default: return .waiting
        }
    }

    /// The account the cookies belong to, as `/user/account` describes it.
    private func finish() async throws -> MusicQRState {
        let json = try await session.eapi("/user/account")
        guard let uid = json[path: "account", "id"]?.string else { return .failed(L10n.text("Sign-in didn't finish; scan the code again.")) }
        let account = MusicAccount(platform: .netease, userID: uid,
                                   nickname: json[path: "profile", "nickname"]?.string ?? "",
                                   avatar: json[path: "profile", "avatarUrl"]?.string.flatMap(URL.init(string:)),
                                   cookies: session.cookies)
        return .success(account)
    }
}

/// The device identity eapi wants, stable per device, in the same store as the other music preferences.
public enum NeteaseDevice {
    public static var id: String {
        let key = "neteaseDeviceID"
        if let saved = UserDefaults.standard.string(forKey: key), saved.count == 52 { return saved }
        let id = String((UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").prefix(52))
        UserDefaults.standard.set(id, forKey: key)
        return id
    }
}

/// Networking through URLSession, for the app's live flows.
public func liveMusicAuthPerform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw MusicProviderError.invalidResponse("not HTTP") }
    return (data, http)
}

extension NeteaseMusicCatalog {
    /// The account's own playlists, created and subscribed alike, the liked-songs one first as
    /// NetEase lists it. Needs the account's cookies; a server refusal surfaces as a business code.
    public static func userPlaylists(account: MusicAccount, perform: @escaping MusicAuthPerform = liveMusicAuthPerform) async throws -> [MusicCollection] {
        let session = NeteaseAccountSession(perform: perform, deviceID: NeteaseDevice.id, cookies: account.cookies)
        let json = try await session.eapi("/user/playlist", ["uid": account.userID, "limit": 2000, "offset": 0, "includeVideo": false])
        let code = json["code"]?.int ?? 0
        guard code == 200 else { throw MusicProviderError.invalidResponse("netease user/playlist: \(code)") }
        return (json["playlist"]?.array ?? []).compactMap(playlist)
    }

    /// Refreshes the account's cookies; NetEase extends them. Cheap enough to call as the shelves load.
    public static func refreshLogin(account: MusicAccount, perform: @escaping MusicAuthPerform = liveMusicAuthPerform) async -> MusicAccount {
        let session = NeteaseAccountSession(perform: perform, deviceID: NeteaseDevice.id, cookies: account.cookies)
        guard let json = try? await session.eapi("/login/refresh"), json["code"]?.int == 200 else { return account }
        var refreshed = account
        refreshed.cookies = session.cookies
        return refreshed
    }
}
