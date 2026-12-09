import Foundation

/// A music platform account the listener signed in to by scanning a code (#2317): what the platform
/// knows them by, and the cookies its requests need. The credentials live in the Keychain
/// (SecretStore), never sync, never log.
public struct MusicAccount: Codable, Sendable, Equatable {
    public var platform: MusicPlatform
    /// NetEase's numeric user ID, QQ's uin.
    public var userID: String
    public var nickname: String
    public var avatar: URL?
    /// Cookie names and values, exactly as the login harvested them.
    public var cookies: [String: String]
    public init(platform: MusicPlatform, userID: String, nickname: String, avatar: URL? = nil, cookies: [String: String]) {
        self.platform = platform; self.userID = userID; self.nickname = nickname; self.avatar = avatar; self.cookies = cookies
    }

    /// The cookies as one header value.
    public var cookieHeader: String { cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ") }
}

/// The signed-in accounts, one per platform, kept in the Keychain. Unlike everything iCloud-synced,
/// accounts stay on the device, as Settings promises.
@MainActor @Observable public final class MusicAccountStore {
    public static let shared = MusicAccountStore()

    public private(set) var accounts: [MusicPlatform: MusicAccount] = [:]
    /// Platforms whose cookies the service has turned away: sign in again. The rest of the account is
    /// kept so the row can say who it was.
    public private(set) var expired: Set<MusicPlatform> = []
    /// Bumped on every sign-in and sign-out, so account shelves refresh.
    public private(set) var revision = 0

    private static let vault = SecretVault(store: SecretStores.app, account: "music-platform-accounts", legacyFile: nil)

    private init() {
        if let saved = (try? Self.vault.read()).flatMap({ $0 }).flatMap({ try? JSONDecoder().decode([String: MusicAccount].self, from: $0) }) {
            for (_, account) in saved { accounts[account.platform] = account }
        }
    }

    public func account(for platform: MusicPlatform) -> MusicAccount? { accounts[platform] }

    public func signIn(_ account: MusicAccount) {
        accounts[account.platform] = account
        expired.remove(account.platform)
        persist()
    }

    public func signOut(_ platform: MusicPlatform) {
        accounts.removeValue(forKey: platform)
        expired.remove(platform)
        persist()
    }

    /// Marks the platform's cookies refused; the shelf offers signing in again.
    public func markExpired(_ platform: MusicPlatform) {
        expired.insert(platform)
        revision += 1
    }

    private func persist() {
        let keyed = Dictionary(uniqueKeysWithValues: accounts.map { ($0.key.rawValue, $0.value) })
        try? Self.vault.write(JSONEncoder().encode(keyed))
        revision += 1
    }
}

/// One scan of a QR login: what the sheet shows.
public enum MusicQRState: Equatable, Sendable {
    /// Nothing yet: the phone has not seen the code.
    case waiting
    /// The phone scanned it; the listener confirms there. The name is the account's, when the platform tells.
    case scanned(String?)
    /// The code died before confirming; the sheet offers a new one.
    case expired
    /// Confirmed: the account is signed in, with the name to show.
    case success(MusicAccount)
    case failed(String)
}

/// The image a platform's code is: QQ hands out a PNG, NetEase a URL the code is drawn from.
public struct MusicQRCode: Sendable {
    public var png: Data?
    public var text: String?
    public init(png: Data? = nil, text: String? = nil) { self.png = png; self.text = text }
}

/// One platform's scan-login flow. `start` fetches a fresh code; `poll` answers its state once,
/// the sheet repeating it every couple of seconds until a terminal state (expired, success, failed).
public protocol MusicQRLoginFlow: Sendable {
    func start() async throws -> MusicQRCode
    func poll() async throws -> MusicQRState
}
