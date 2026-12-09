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
    /// Login answers which are not cookies. QQ's encrypted uin is one: playlist requests send it
    /// as a parameter, and sending it back as a cookie would only muddy the session.
    public var extra: [String: String]
    public init(platform: MusicPlatform, userID: String, nickname: String, avatar: URL? = nil, cookies: [String: String], extra: [String: String] = [:]) {
        self.platform = platform; self.userID = userID; self.nickname = nickname; self.avatar = avatar; self.cookies = cookies; self.extra = extra
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        platform = try container.decode(MusicPlatform.self, forKey: .platform)
        userID = try container.decode(String.self, forKey: .userID)
        nickname = try container.decode(String.self, forKey: .nickname)
        avatar = try container.decodeIfPresent(URL.self, forKey: .avatar)
        cookies = try container.decode([String: String].self, forKey: .cookies)
        extra = try container.decodeIfPresent([String: String].self, forKey: .extra) ?? [:]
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

    /// Saves renewed cookies without bumping the shelf revision: the account is the same one, so
    /// there is nothing to reload. A sign-out or newer sign-in since the refresh started wins.
    func updateCredentials(_ account: MusicAccount, replacing previous: MusicAccount) {
        guard account != previous, accounts[account.platform] == previous else { return }
        accounts[account.platform] = account
        persist(notify: false)
    }

    /// Marks the platform's cookies refused; the shelf offers signing in again.
    public func markExpired(_ platform: MusicPlatform) {
        guard expired.insert(platform).inserted else { return }
        revision += 1
    }

    private func persist(notify: Bool = true) {
        let keyed = Dictionary(uniqueKeysWithValues: accounts.map { ($0.key.rawValue, $0.value) })
        try? Self.vault.write(JSONEncoder().encode(keyed))
        if notify { revision += 1 }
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

/// A signed-in platform's own playlists, cached for the Music page. A failed refresh keeps the last
/// answer: a train ride should not empty the shelf, and signing out clears it through `load()`.
@MainActor @Observable public final class MusicAccountLibrary {
    public static let shared = MusicAccountLibrary()

    public private(set) var playlists: [MusicPlatform: [MusicCollection]] = [:]
    public private(set) var loading: Set<MusicPlatform> = []
    private var loadedRevision = -1

    private init() {}

    /// Refreshes the shelves when the accounts changed. NetEase and QQ are fetched together; one
    /// platform's failure never costs the other's shelf.
    public func load() async {
        let store = MusicAccountStore.shared
        let revision = store.revision
        guard revision != loadedRevision else { return }
        loadedRevision = revision
        let accounts = store.accounts.filter { !store.expired.contains($0.key) }
        for platform in MusicPlatform.musicAccounts where accounts[platform] == nil {
            playlists.removeValue(forKey: platform)
        }
        loading = Set(accounts.keys.filter { MusicPlatform.musicAccounts.contains($0) })
        let answers = await withTaskGroup(of: (MusicPlatform, [MusicCollection]?, MusicProviderError?).self) { group in
            for (platform, account) in accounts where MusicPlatform.musicAccounts.contains(platform) {
                group.addTask {
                    var effective = account
                    if platform == .netease {
                        effective = await NeteaseMusicCatalog.refreshLogin(account: account)
                        await store.updateCredentials(effective, replacing: account)
                    }
                    do {
                        switch platform {
                        case .netease: return (platform, try await NeteaseMusicCatalog.userPlaylists(account: effective), nil)
                        case .qq: return (platform, try await QQMusicCatalog.userPlaylists(account: effective), nil)
                        default: return (platform, [], nil)
                        }
                    } catch {
                        return (platform, nil, MusicProviderError(error))
                    }
                }
            }
            var answers: [MusicPlatform: (collections: [MusicCollection]?, failure: MusicProviderError?)] = [:]
            for await (platform, collections, failure) in group { answers[platform] = (collections, failure) }
            return answers
        }
        for platform in MusicPlatform.musicAccounts {
            loading.remove(platform)
            guard let answer = answers[platform] else { continue }
            if let collections = answer.collections {
                playlists[platform] = collections
            } else if let failure = answer.failure {
                if MusicAccountLibrary.isExpired(failure) { store.markExpired(platform) }
                Diagnostics.shared.record(.warning, "music.accounts", "\(platform.rawValue) playlists failed: \(failure.detail)")
            }
        }
    }

    /// Whether the platform clearly refused the cookies rather than the network or deployment failing.
    private static func isExpired(_ failure: MusicProviderError) -> Bool {
        let detail = failure.detail
        return detail.contains("user/playlist: 301") || detail.contains("user/playlist: 302") || detail.contains("user/playlist: 401")
            || detail.contains("qq user/playlist: 1000") || detail.contains("qq user/playlist: 104401") || detail.contains("qq user/playlist: 104400")
    }
}

public extension MusicPlatform {
    /// The platforms a listener can sign in to for their own playlists.
    static var musicAccounts: [MusicPlatform] { [.netease, .qq] }
}
