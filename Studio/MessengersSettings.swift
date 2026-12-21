import Messengers
import SwiftUI

/// Settings → Messengers: the user's bots in Telegram, Discord and others, any number of each, passing messages from
/// the chats allowed to the default agent while AI Studio runs.
struct MessengersSettings: View {
    @State private var service = MessengerService.shared
    @State private var editing: MessengerConnection?

    var body: some View {
        Form {
            Section {
                if let error = service.migrationError { Text(verbatim: error).foregroundStyle(.red) }
                if service.connections.isEmpty {
                    Text("No messengers yet.").foregroundStyle(.secondary)
                }
                ForEach(service.connections) { connection in
                    Button { editing = connection } label: {
                        HStack(spacing: 10) {
                            Image(systemName: connection.kind.symbol)
                                .foregroundStyle(connection.kind.tint)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: connection.name.isEmpty ? connection.kind.title : connection.name)
                                MessengerStatusText(connection: connection, service: service).font(.caption)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Menu {
                    ForEach(MessengerKind.allCases) { kind in
                        Button { editing = service.add(kind) } label: { Label(kind.title, systemImage: kind.symbol) }
                    }
                } label: {
                    Label("Add Messenger", systemImage: "plus")
                }
                .fixedSize()
            } header: {
                Text("Connected")
            } footer: {
                Text("Each bot passes messages from the chats you allow to the default agent while AI Studio runs, a conversation per chat; /new in the chat starts a new one. Several bots of one messenger can be connected — for different accounts, servers or people.")
            }
        }
        .formStyle(.grouped)
        #if DEBUG
        // `-StudioSheet messenger` opens a made-up Telegram bot, kept only in memory, for screenshots.
        .onAppear { if DebugSheet.wants("messenger") { editing = MessengerConnection(kind: .telegram, name: "Team bot", chats: ["123456789"]) } }
        #endif
        .sheet(item: $editing) { connection in
            MessengerEditor(connection: connection, service: service) { editing = nil }
        }
    }
}

extension MessengerKind {
    var symbol: String {
        switch self {
        case .telegram: "paperplane.fill"
        case .discord: "gamecontroller.fill"
        }
    }

    var tint: Color {
        switch self {
        case .telegram: Color(red: 0.16, green: 0.63, blue: 0.89)
        case .discord: Color(red: 0.35, green: 0.40, blue: 0.95)
        }
    }

    /// How to make the bot and what to paste.
    var setup: LocalizedStringKey {
        switch self {
        case .telegram:
            "Make a bot with @BotFather in Telegram and paste the token it gives. Write to the bot: it answers with your chat’s id, which shows up below to allow."
        case .discord:
            "In Discord’s Developer Portal make an application, then under Bot reset the token and paste it here, and turn on Message Content Intent. Invite the bot to your server (OAuth2 → URL Generator, scope “bot”, permissions to read and send messages). Allow a channel by its id, or write to the bot directly: it answers with the id."
        }
    }
}

private struct MessengerStatusText: View {
    let connection: MessengerConnection
    let service: MessengerService

    var body: some View {
        switch service.states[connection.id] {
        case nil:
            Text(connection.isEnabled ? "No token" : "Off").foregroundStyle(.secondary)
        case .connecting?:
            Text("Connecting…").foregroundStyle(.secondary)
        case .connected(let bot)?:
            Text("Answering as \(Text(verbatim: bot).fontWeight(.semibold))").foregroundStyle(.green)
        case .failed(let message)?:
            Text(verbatim: message).foregroundStyle(.red).lineLimit(2)
        }
    }
}

/// One connection: its name, token, whether it answers, which chats, and how changes go.
private struct MessengerEditor: View {
    @State var connection: MessengerConnection
    let service: MessengerService
    let close: () -> Void
    @State private var token = ""
    @State private var hasToken = false
    @State private var chats = ""
    @State private var problem: String?
    @State private var confirmsRemoval = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $connection.name)
                    LabeledContent("Bot token") {
                        if hasToken {
                            HStack {
                                Text("Saved in the keychain").foregroundStyle(.secondary)
                                Button("Replace") { hasToken = false }
                            }
                        } else {
                            SecureField("Bot token", text: $token, prompt: Text("Paste the token"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    Toggle("Answer messages", isOn: $connection.isEnabled)
                    Picker("Project for direct messages", selection: $connection.projectID) {
                        Text("Off").tag(UUID?.none)
                        ForEach(MessengerService.shared.workspaces?.projects() ?? []) { project in
                            Text(verbatim: project.name).tag(Optional(project.id))
                        }
                    }
                    Text("Allowed direct chats can use /tasks for status and /task title to queue work after approval.")
                        .font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Status") { MessengerStatusText(connection: connection, service: service) }
                    if let problem {
                        Text(verbatim: problem).foregroundStyle(.red)
                    }
                } header: {
                    Label(connection.kind.title, systemImage: connection.kind.symbol)
                } footer: {
                    Text(connection.kind.setup)
                }
                Section {
                    TextField("Chat ids", text: $chats, prompt: Text(verbatim: connection.kind == .discord ? "1234567890123456789" : "123456789, -100…"))
                    ForEach(service.strangers[connection.id] ?? [], id: \.id) { stranger in
                        HStack {
                            Text(verbatim: (stranger.name.isEmpty ? "" : stranger.name + " · ") + stranger.id)
                            Spacer()
                            Button("Allow") {
                                var ids = MessengerConnection.chats(from: chats)
                                if !ids.contains(stranger.id) { ids.append(stranger.id) }
                                chats = ids.joined(separator: ", ")
                            }
                        }
                    }
                    Picker("Changes", selection: $connection.asks) {
                        Text("Declined: the agent only reads").tag(false)
                        Text("Asked for in the chat with Allow and Deny").tag(true)
                    }
                } header: {
                    Text("Who may write")
                } footer: {
                    Text("Only these chats reach the agent. Someone else who writes to the bot directly is told their chat’s id; chats in groups and servers just show up here to allow.")
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Remove…", role: .destructive) { confirmsRemoval = true }
                Spacer()
                Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 560, height: 560)
        .onAppear {
            hasToken = service.hasToken(connection)
            chats = connection.chats.joined(separator: ", ")
        }
        .confirmationDialog("Remove this messenger?", isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) {
                service.remove(connection)
                close()
            }
        } message: {
            Text("The bot stops answering and its token is deleted from the keychain.")
        }
    }

    private func save() {
        connection.chats = MessengerConnection.chats(from: chats)
        let pasted = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !pasted.isEmpty { try service.setToken(pasted, of: connection) }
            service.update(connection)
            close()
        } catch {
            problem = error.localizedDescription
        }
    }
}
