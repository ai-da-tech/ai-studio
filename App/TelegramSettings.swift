import Messengers
import SwiftUI

/// Settings → Telegram: a bot of the user's that passes messages from their chats to the default agent.
struct TelegramSettings: View {
    @State private var service = TelegramGatewayService.shared
    @State private var token = ""
    @State private var hasToken = false
    @State private var chats = ""
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                if hasToken {
                    LabeledContent("Bot token") {
                        HStack {
                            Text("Saved in the keychain").foregroundStyle(.secondary)
                            Button("Remove") {
                                try? TelegramGatewayService.token.delete()
                                hasToken = false
                                service.restart()
                            }
                        }
                    }
                } else {
                    LabeledContent("Bot token") {
                        HStack {
                            SecureField("Bot token", text: $token, prompt: Text(verbatim: "123456:ABC…"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                            Button("Save") {
                                do {
                                    try TelegramGatewayService.token.save(token.trimmingCharacters(in: .whitespacesAndNewlines))
                                    token = ""
                                    hasToken = true
                                    problem = nil
                                    service.restart()
                                } catch {
                                    problem = error.localizedDescription
                                }
                            }
                            .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
                Toggle("Answer messages in Telegram", isOn: Binding(get: { service.isEnabled }, set: { service.isEnabled = $0 }))
                    .disabled(!hasToken)
                LabeledContent("Status") { status }
                if let problem {
                    Text(verbatim: problem).foregroundStyle(.red)
                }
            } header: {
                Text("Bot")
            } footer: {
                Text("Make a bot with @BotFather in Telegram and paste the token it gives. AI Studio takes the bot’s messages while it runs and passes them to the default agent, a conversation per chat; /new in the chat starts a new one.")
            }
            Section {
                TextField("Chat ids", text: $chats, prompt: Text(verbatim: "123456789, -100…"))
                    .onSubmit(saveChats)
                ForEach(service.strangers, id: \.id) { stranger in
                    HStack {
                        Text(verbatim: (stranger.name.isEmpty ? "" : stranger.name + " · ") + String(stranger.id))
                        Spacer()
                        Button("Allow") {
                            service.allow(stranger.id)
                            chats = service.chats
                        }
                    }
                }
                Picker("Changes", selection: Binding(get: { service.asks }, set: { service.asks = $0 })) {
                    Text("Declined: the agent only reads").tag(false)
                    Text("Asked for in the chat with Allow and Deny").tag(true)
                }
            } header: {
                Text("Who may write")
            } footer: {
                Text("Only these chats reach the agent. Anyone else who writes to the bot is told their chat’s id, and shows up here to allow.")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            hasToken = ((try? TelegramGatewayService.token.read()) ?? nil)?.isEmpty == false
            chats = service.chats
        }
        .onDisappear(perform: saveChats)
    }

    private func saveChats() {
        guard chats != service.chats else { return }
        service.chats = chats
        service.restart()
    }

    @ViewBuilder private var status: some View {
        switch service.state {
        case .off:
            Text("Off").foregroundStyle(.secondary)
        case .on(.connecting):
            Text("Connecting…").foregroundStyle(.secondary)
        case .on(.connected(let bot)):
            Text("Answering as \(Text(verbatim: "@" + bot).fontWeight(.semibold))").foregroundStyle(.green)
        case .on(.failed(let message)):
            Text(verbatim: message).foregroundStyle(.red)
        }
    }
}
