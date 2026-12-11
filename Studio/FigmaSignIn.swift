import AppKit
import MCPKit
import StudioArt
import StudioServers
import SwiftUI

/// Signing in to Figma with the user's own OAuth app, for AI Studio's Figma server: the callback URL to register in
/// the app, Sign In with Figma — the browser opens Figma's page and comes back to AI Studio — and who is signed in.
struct FigmaSignIn: View {
    /// The app's id and secret as entered, or read from the Keychain for a saved server; nil for AI Studio's own.
    var credentials: (() throws -> (id: String, secret: String))?
    @State private var signedIn = false
    @State private var working: Task<Void, Never>?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if credentials != nil {
            LabeledContent("Callback URL") {
                HStack(spacing: 6) {
                    Text(verbatim: FigmaOAuth.redirect.absoluteString)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(FigmaOAuth.redirect.absoluteString, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy")
                    .accessibilityLabel("Copy")
                }
            }
            Text("Add it to the app's callback URLs at figma.com/developers/apps, with the scopes current_user:read, file_content:read and file_comments:read.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if working != nil {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in the browser")
                        .foregroundStyle(.secondary)
                    Button("Cancel") { working?.cancel() }
                } else if signedIn {
                    Label("Signed in", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(StudioColor.success)
                    Button("Sign In Again", action: signIn)
                    Button("Sign Out") {
                        if let oauth = try? oauth() { oauth.signOut() }
                        signedIn = false
                    }
                } else {
                    Button("Sign In with Figma…", action: signIn)
                }
            }
            if let problem {
                Text(verbatim: problem)
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .textSelection(.enabled)
            }
        }
        .onAppear { signedIn = (try? oauth())?.isSignedIn == true }
    }

    private func oauth() throws -> FigmaOAuth {
        guard let credentials else {
            guard let app = FigmaOAuth.builtIn else { throw FigmaOAuth.Problem("This copy of AI Studio has no Figma app of its own.") }
            return app
        }
        let (id, secret) = try credentials()
        guard !id.isEmpty, !secret.isEmpty else { throw FigmaOAuth.Problem("Enter the app's client ID and secret first.") }
        return FigmaOAuth(clientID: id, clientSecret: secret)
    }

    private func signIn() {
        problem = nil
        let oauth: FigmaOAuth
        do { oauth = try self.oauth() } catch { problem = error.localizedDescription; return }
        working = Task {
            defer { working = nil }
            do {
                let attempt = oauth.start()
                // Figma asks for a real browser, not a view inside the app.
                let callback = try await LoopbackSignIn(redirect: FigmaOAuth.redirect) { url in
                    await MainActor.run { _ = NSWorkspace.shared.open(url) }
                }.presentAuthorizationURL(attempt.url)
                try await oauth.finish(attempt, callback: callback)
                signedIn = true
            } catch is CancellationError {
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
