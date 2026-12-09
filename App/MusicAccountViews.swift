import SwiftUI
import TVCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// NetEase Cloud Music and QQ Music in Music Settings: scan-sign-in rows, the account they landed
/// on, and sign-out. The cookies stay in this device's Keychain and never sync.
struct MusicAccountsSection: View {
    @State private var signingIn: MusicPlatform?

    private var signingInBinding: Binding<Bool> {
        Binding(get: { signingIn != nil }, set: { if !$0 { signingIn = nil } })
    }

    var body: some View {
        #if os(tvOS)
        TVSettingsSection(title: L10n.text("Accounts"), footer: Self.note) {
            ForEach(MusicPlatform.musicAccounts, id: \.self) { platform in
                row(platform)
            }
        }
        .fullScreenCover(isPresented: signingInBinding) {
            if let signingIn { MusicQRLoginView(platform: signingIn) }
        }
        #else
        Section {
            ForEach(MusicPlatform.musicAccounts, id: \.self) { platform in
                row(platform)
            }
        } header: {
            Text(L10n.text("Accounts"))
        } footer: {
            Text(Self.note)
        }
        .sheet(isPresented: signingInBinding) {
            if let signingIn {
                MusicSheet(title: L10n.text("Sign In to %@", signingIn.name), symbol: "qrcode") {
                    MusicQRLoginView(platform: signingIn)
                }
            }
        }
        #endif
    }

    private static var note: String {
        L10n.text("Sign in to see the playlists you made and collected. Accounts stay on each device.")
    }

    @ViewBuilder private func row(_ platform: MusicPlatform) -> some View {
        let accounts = MusicAccountStore.shared
        let account = accounts.account(for: platform)
        let expired = accounts.expired.contains(platform)
        let status = account == nil ? L10n.text("Not Signed In") : expired ? L10n.text("Sign-in expired") : (account?.nickname.isEmpty == false ? account?.nickname : nil) ?? L10n.text("Signed In")
        #if os(tvOS)
        TVSettingsAction(title: platform.name, value: status, busy: false) { signingIn = platform }
        if account != nil {
            TVSettingsAction(title: L10n.text("Sign Out of %@", platform.name), destructive: true) {
                MusicAccountStore.shared.signOut(platform)
            }
        }
        #else
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(platform.name)
                Text(status).font(.caption).foregroundStyle(expired ? AnyShapeStyle(Brand.amber) : AnyShapeStyle(.secondary))
            }
            Spacer()
            if account == nil || expired {
                Button(L10n.text("Sign In")) { signingIn = platform }.settingsButton()
            } else {
                Button(L10n.text("Sign Out")) { MusicAccountStore.shared.signOut(platform) }.settingsButton()
            }
        }
        #endif
    }
}

/// Scanning NetEase Cloud Music's or QQ Music's code to sign in. The platform's flow owns the
/// protocol; this view owns only the code, the status and the poll, like the cloud drives' sign-in.
struct MusicQRLoginView: View {
    let platform: MusicPlatform
    @Environment(\.dismiss) private var dismiss
    @State private var flow: (any MusicQRLoginFlow)?
    @State private var code: MusicQRCode?
    @State private var state = MusicQRState.waiting
    @State private var error: String?
    @State private var attempt = 0

    private var title: String { L10n.text("Sign In to %@", platform.name) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: spacing) { codeView; details }
            ScrollView { VStack(alignment: .leading, spacing: spacing) { codeView; details } }
        }
        .padding(spacing)
        #if os(macOS)
        .frame(minWidth: 620, minHeight: 340)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .screenBackdrop()
        #endif
        .task(id: attempt) { await run() }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                #if os(tvOS)
                Text(title).font(.title2.weight(.bold))
                #endif
                #if os(iOS)
                Text(L10n.text("Open the %@ app on another phone, scan this code, and confirm the sign-in.", platform.name))
                    .font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(L10n.text("Signing in on this device? Take a screenshot and choose it in the app's scan screen."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                #else
                Text(L10n.text("Open the %@ app on your phone, scan this code, and confirm the sign-in.", platform.name))
                    .font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                #endif
            }
            status
            HStack(spacing: 16) {
                if expired || error != nil || failedMessage != nil {
                    Button(L10n.text("Get New Code")) { attempt += 1 }.settingsButton(prominent: true)
                }
                Button(L10n.text("Cancel")) { dismiss() }.settingsButton()
            }
        }
        .frame(maxWidth: 620, alignment: .leading)
    }

    @ViewBuilder private var codeView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.white)
            if let png = code?.png, let image = platformImage(png) {
                image.interpolation(.none).resizable().scaledToFit()
                    .accessibilityLabel(L10n.text("Sign-in code"))
                    .padding(28).opacity(expired ? 0.15 : 1)
            } else if let text = code?.text, let image = QRCode.image(text, scale: 12) {
                Image(image, scale: 1, label: Text(L10n.text("Sign-in code"))).interpolation(.none).resizable().scaledToFit()
                    .padding(28).opacity(expired ? 0.15 : 1)
            } else if error == nil {
                ProgressView().tint(.black)
            }
            if expired {
                Image(systemName: "arrow.clockwise").font(.system(size: 64, weight: .semibold)).foregroundStyle(.black.opacity(0.6))
            }
        }
        .frame(width: codeSize, height: codeSize)
        .loadingFocus(takeFocus: true) { dismiss() }
    }

    @ViewBuilder private var status: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Brand.amber)
        } else if let failedMessage {
            Label(failedMessage, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Brand.amber)
        } else if expired {
            Label(L10n.text("This code has expired."), systemImage: "clock.badge.exclamationmark").foregroundStyle(.secondary)
        } else if case .scanned(let name) = state {
            HStack(spacing: 12) {
                ProgressView()
                Text(name.map { L10n.text("Scanned as %@. Confirm the sign-in on your phone.", $0) }
                     ?? L10n.text("Scanned. Confirm the sign-in on your phone."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else if code != nil {
            HStack(spacing: 12) {
                ProgressView()
                Text(L10n.text("Waiting for you to scan…")).foregroundStyle(.secondary)
            }
        }
    }

    private var expired: Bool { state == .expired }
    private var failedMessage: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    private func run() async {
        flow = nil; code = nil; error = nil; state = .waiting
        do {
            let flow: any MusicQRLoginFlow = platform == .netease ? NeteaseQRLogin.live() : QQMusicQRLogin.live()
            self.flow = flow
            code = try await flow.start()
            var dropped = 0
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2))
                let next: MusicQRState
                do { next = try await flow.poll(); dropped = 0 }
                catch let failure as URLError where failure.code != .cancelled && dropped < Self.droppedPolls {
                    // Scanning on this phone means leaving for the music app; iOS can drop the poll
                    // while Yingxia is suspended. The same code is still good, so ask again (#531).
                    dropped += 1
                    continue
                }
                state = next
                switch next {
                case .waiting, .scanned: continue
                case .expired, .failed: return
                case .success(let account):
                    MusicAccountStore.shared.signIn(account)
                    dismiss()
                    return
                }
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { Diagnostics.shared.failure("music.accounts", "\(platform.rawValue) code sign-in", error) }
            self.error = error.localizedDescription
        }
    }

    /// Status requests in a row that may fail on the network before the code is given up.
    private static let droppedPolls = 5
    private var codeSize: CGFloat {
        #if os(tvOS)
        440
        #else
        240
        #endif
    }
    private var spacing: CGFloat {
        #if os(tvOS)
        80
        #else
        32
        #endif
    }
}

/// The PNG a platform's scan login hands out, as a SwiftUI image on whichever platform this is.
private func platformImage(_ data: Data) -> Image? {
    #if os(macOS)
    NSImage(data: data).map { Image(nsImage: $0) }
    #else
    UIImage(data: data).map { Image(uiImage: $0) }
    #endif
}

/// The signed-in platforms' own playlists on the Music page, ahead of the public charts and picks.
/// They are ordinary collections: opening one uses the same playlist page, queue and history as any other.
struct MusicAccountShelves: View {
    let openSettings: () -> Void

    var body: some View {
        let accounts = MusicAccountStore.shared
        let library = MusicAccountLibrary.shared
        let sections = MusicPlatform.musicAccounts.compactMap { platform -> MusicBrowseSection? in
            guard accounts.account(for: platform) != nil, !accounts.expired.contains(platform),
                  let collections = library.playlists[platform], !collections.isEmpty else { return nil }
            return MusicBrowseSection(id: "account-" + platform.rawValue, title: platform.name, collections: collections)
        }
        let expired = MusicPlatform.musicAccounts.filter { accounts.account(for: $0) != nil && accounts.expired.contains($0) }
        Group {
            if !sections.isEmpty || !expired.isEmpty {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(expired, id: \.self) { platform in
                        Button(action: openSettings) {
                            HStack(spacing: MusicLayout.gap) {
                                Image(systemName: "person.crop.circle.badge.exclamationmark")
                                    .font(.system(size: MusicLayout.art * 0.42, weight: .semibold)).foregroundStyle(.white)
                                    .frame(width: MusicLayout.art, height: MusicLayout.art)
                                    .background(Brand.amber.gradient, in: RoundedRectangle(cornerRadius: MusicLayout.art * 0.3, style: .continuous))
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(platform.name).font(.headline).lineLimit(1).foregroundStyle(.primary)
                                    Text(L10n.text("Sign-in expired. Sign in again.")).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .glassRow()
                        .tvFocusSection()
                    }
                    if !sections.isEmpty { MusicBrowseShelves(sections: sections) }
                }
                .padding(.bottom, 28)
            }
        }
        .task(id: accounts.revision) { await library.load() }
    }
}
