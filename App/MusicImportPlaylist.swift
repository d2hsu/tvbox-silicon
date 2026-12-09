import SwiftUI
import TVCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Importing a playlist by its share link (#3121): paste what NetEase Cloud Music or QQ Music hands
/// out for Share, the importer finds the playlist and likes it. On Apple TV typing a link is a chore,
/// but liked collections sync through iCloud, so one imported on the phone waits there.
struct MusicPlaylistImportView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var importing = false
    @State private var error: MusicImportError?

    var body: some View {
        #if os(tvOS)
        TVSettingsSubpage(symbol: "square.and.arrow.down", title: L10n.text("Import Playlist")) {
            TVSettingsSection(footer: error?.localizedDescription ?? L10n.text("Liked albums and playlists sync through iCloud: one imported on the phone or the Mac waits here.")) {
                TVSettingsAction(title: L10n.text("Playlist Link"), value: importing ? L10n.text("Fetching the playlist…") : text.isEmpty ? L10n.text("Not set") : text, busy: importing) { editing = true }
            }
        }
        .alert(L10n.text("Playlist Link"), isPresented: $editing) {
            TextField(L10n.text("https://music.163.com/playlist?id=…"), text: $text)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button(L10n.text("Import")) { `import`() }
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
        #else
        MusicSheet(title: L10n.text("Import Playlist"), symbol: "square.and.arrow.down") {
            Form {
                Section {
                    TextField(L10n.text("Playlist link or shared text"), text: $text)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    #if !os(tvOS)
                    Button(L10n.text("Paste")) { paste() }
                    #endif
                } footer: {
                    if let error { Text(error.localizedDescription) }
                }
                Section {
                    Button(action: `import`) {
                        HStack {
                            Text(L10n.text("Import"))
                            if importing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(importing || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .padding()
            #endif
        }
        #endif
    }

    #if os(tvOS)
    @State private var editing = false
    #endif

    private func paste() {
        #if os(iOS)
        if let value = UIPasteboard.general.string { text = value }
        #elseif os(macOS)
        if let value = NSPasteboard.general.string(forType: .string) { text = value }
        #endif
    }

    private func `import`() {
        guard !importing else { return }
        importing = true
        error = nil
        let pasted = text
        Task {
            do {
                let collection = try await MusicPlaylistImporter().import(pasted)
                store.favorites.add(collection)
                dismiss()
            } catch let failure as MusicImportError {
                self.error = failure
                importing = false
            } catch {
                self.error = .unreachable
                importing = false
            }
        }
    }
}
