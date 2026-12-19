import Kube
import StudioArt
import SwiftUI

/// A connection's label. The native disclosure group aligns chevrons at each depth.
struct ConnectionHeader: View {
    /// Its icon's size: the rows' under it, so the connection's icon is no smaller than what it holds (it was 15, a
    /// size smaller, 2026-12-15) — and no larger: the rows are drawn as the file tree's since 2026-12-17.
    static let iconSize: CGFloat = NavigatorLabelStyle.symbolSize
    /// The room the icon takes: the rows', so the connection's name starts where their names do. With the gap after
    /// it (`iconGap` short of the header's own spacing) it is the rows' icon box and spacing.
    static let iconWidth: CGFloat = NavigatorLabelStyle.iconBox
    /// Taken off the header's spacing after the icon, which is 5 where the rows' is 4.
    static let iconGap: CGFloat = NavigatorLabelStyle.spacing - 5
    static let nameOffset = iconWidth + NavigatorLabelStyle.spacing

    let icon: String
    let name: String
    var details: [String?] = []
    var help: LocalizedStringKey = "Connect again"
    enum Status {
        case connecting, connected, signedOut, failed(String)

        var label: Text {
            switch self {
            case .connecting: Text("Connecting…")
            case .connected: Text("Connection open")
            case .signedOut: Text("Sign In…")
            case .failed(let message): Text(verbatim: message)
            }
        }
    }

    let status: Status
    private var problem: String? {
        if case .failed(let message) = status { message } else { nil }
    }
    let isExpanded: Binding<Bool>
    /// Whether the header brings its own menu — Connect Again, Remove from Project; a page with a menu of its own
    /// puts `RemoveConnectionButton` into that.
    var ownMenu = true
    /// What it is known by when dragged into another place: its name unless given (a cluster's context).
    var orderID: String?
    /// What it is, in a word, a symbol and a color, after its name — a cluster's environment, so production never
    /// looks like test (the user's review, 2026-12-16).
    var tag: ConnectionTag?
    var separateDetails = false
    let reload: () -> Void

    /// Drop a redundant environment suffix only when the full name cannot fit beside its badge.
    private func compactName(_ environment: ConnectionTag?) -> String {
        guard let environment, let last = name.split(separator: " ").last,
              last.lowercased() == environment.short.lowercased(), last.count < name.count else { return name }
        let base = name.dropLast(last.count).trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? name : base.replacingOccurrences(of: " - ", with: " ")
    }

    var body: some View {
        let shown = details.compactMap { $0 }.filter { !$0.isEmpty }
        let environment = tag ?? ConnectionTag(name: name, place: shown.last)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) {
                // Dragged by its icon and name, into another place among the connections.
                HStack(spacing: 3) {
                    // No smaller than the icons of the rows under it: the connection holds them.
                    Image(systemName: icon)
                        .font(.system(size: Self.iconSize))
                        .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                        .frame(width: Self.iconWidth)
                        .padding(.trailing, Self.iconGap)
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: name).fixedSize()
                        Text(verbatim: compactName(environment)).minimumScaleFactor(0.85)
                    }
                        .accessibilityLabel(Text(verbatim: name))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(problem == nil ? .primary : .secondary)
                        .lineLimit(1)
                        // Names that differ at the end (…-preprod, …-prod) stay told apart when cut.
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    Group {
                        switch status {
                        case .connected: Circle().fill(StudioColor.success).frame(width: 6, height: 6)
                        case .connecting: Image(systemName: "clock").foregroundStyle(.secondary)
                        case .signedOut: Image(systemName: "lock").foregroundStyle(.secondary)
                        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
                        }
                    }
                    .font(.caption)
                    .frame(width: 11)
                    .help(status.label)
                    .accessibilityLabel(status.label)
                    Spacer(minLength: 0)
                    if !separateDetails, case .connected = status, let place = shown.last {
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: place).font(.caption).foregroundStyle(.secondary).fixedSize()
                            Color.clear.frame(width: 0, height: 0)
                        }
                    }
                    if let tag = environment {
                        // Short, so the name keeps its room; the whole word on hover and for VoiceOver.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 3) {
                                Image(systemName: tag.symbol).symbolRenderingMode(.monochrome).imageScale(.small)
                                Text(verbatim: tag.short)
                            }.fixedSize()
                            Text(verbatim: tag.short).fixedSize()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tag.color)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(tag.color.opacity(0.16), in: Capsule())
                        .help(Text(verbatim: tag.title))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: tag.title))
                    }
                }
                // A click on the icon or name opens it, as the chevron does.
                .reorderHandle(orderID ?? name) { isExpanded.wrappedValue.toggle() }
                Button(action: reload) {
                    // As tall as the name: a taller button spread the headers apart (the user, 2026-12-17).
                    Image(systemName: "arrow.clockwise").font(.callout)
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(help)
                .accessibilityLabel(help)
            }
            if separateDetails {
                Group {
                    if let problem {
                        Text(verbatim: ConnectionProblem.short(problem)).foregroundStyle(StudioColor.failure)
                    } else {
                        Text(verbatim: shown.last ?? " ").foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.caption)
                .padding(.leading, Self.nameOffset)
            }
        }
        .help(Text(verbatim: ([name] + shown + [problem].compactMap { $0 }).joined(separator: "\n")))
        .selectionDisabled()
        .textCase(nil)
        .listRowInsets(.vertical, 1)
        .reorderTarget(orderID ?? name)
        .contextMenu {
            if ownMenu {
                Button("Connect Again", action: reload)
                RemoveConnectionButton(name: name, disconnects: false)
            }
        }
    }
}

extension EnvironmentValues {
    /// Takes a connection — the project's MCP server of that name — out of the project, after asking; nil where
    /// connections can't be removed.
    @Entry var removeConnection: ConnectionRemoval?
    /// Closes a connection the page holds open until Connect is pressed; nil where connections stay open.
    @Entry var disconnectConnection: ConnectionRemoval?
}

/// What removes or disconnects a connection; equal to itself always, so the environment doesn't redraw for a new closure.
struct ConnectionRemoval: Equatable {
    let run: (String) -> Void
    static func == (_: Self, _: Self) -> Bool { true }
}

/// "Disconnect" and "Remove from Project…" in a connection's menu, the same on every page.
struct RemoveConnectionButton: View {
    let name: String
    /// False where the connection is already disconnected.
    var disconnects = true
    @Environment(\.removeConnection) private var remove
    @Environment(\.disconnectConnection) private var disconnect

    var body: some View {
        if disconnects, let disconnect {
            Button("Disconnect") { disconnect.run(name) }
        }
        if let remove {
            Divider()
            Button("Remove from Project…") { remove.run(name) }
        }
    }
}

/// A connection that can't be reached, under its header: one quiet line — what went wrong, without the address the
/// header already shows or the system's error codes — the whole message on hover.
struct ConnectionProblem: View {
    let message: String

    var body: some View {
        Label {
            Text(verbatim: Self.short(message))
                .lineLimit(1)
                .truncationMode(.tail)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(StudioColor.waiting)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(Text(verbatim: message))
        .selectionDisabled()
    }

    /// "localhost:27018: localhost:27018 can't be reached: Connection refused" → "Can't connect · Connection refused";
    /// "The operation couldn't be completed. (Network.NWError error 61 - Connection refused)" → the same.
    static func short(_ message: String) -> String {
        var reason = message
        if let range = reason.range(of: #"\(Network\.NWError error \d+ - ([^)]+)\)"#, options: .regularExpression) {
            reason = String(reason[range]).replacingOccurrences(of: #"^\(Network\.NWError error \d+ - "#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: ")"))
        } else if let range = reason.range(of: "can't be reached: ") {
            reason = String(reason[range.upperBound...])
        } else if let range = reason.range(of: "can't be reached", options: .backwards) {
            reason = String(reason[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ":. "))
        }
        reason = reason.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).trimmingCharacters(in: .whitespaces)
        if reason.localizedCaseInsensitiveContains("could not connect") { reason = "" }
        let unreachable = message.contains("can't be reached") || message.contains("NWError") || message.localizedCaseInsensitiveContains("could not connect")
        guard unreachable else { return reason }
        return reason.isEmpty ? String(localized: "Can't connect") : reason
    }
}

/// A page whose connection didn't answer — a database, a broker, a cluster: said once, in the middle, the same on
/// every page, with what went wrong (the whole message on hover), where to look, and Connect Again.
struct ConnectionUnreachable: View {
    let name: String
    let message: String
    var hint: LocalizedStringKey = "If it is reached through a VPN, connect it first."
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(StudioColor.failure)
            Text("\(name) didn't answer").font(.headline)
            Text(verbatim: shown)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .help(Text(verbatim: message))
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Connect Again", action: retry)
        }
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The message in short where it is a network failure's, whole otherwise.
    private var shown: String {
        let short = ConnectionProblem.short(message)
        return short.isEmpty ? message : short
    }
}

/// A connection the user disconnected, in place of its section: the name, greyed, and Connect — nothing is read from
/// it, and nothing reconnects it on its own, until then.
struct DisconnectedConnection: View {
    let icon: String
    let name: String
    /// What it is known by when dragged into another place: its name unless given.
    var orderID: String?
    let connect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: ConnectionHeader.iconSize))
                        .foregroundStyle(.tertiary)
                        .frame(width: ConnectionHeader.iconWidth)
                        .padding(.trailing, ConnectionHeader.iconGap)
                    Text(verbatim: name)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .reorderHandle(orderID ?? name)
                Spacer(minLength: 2)
                // As light as the others' reload button, so the row is no taller than theirs.
                Button("Connect", action: connect)
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .fixedSize()
            }
            .frame(height: 18)
            if orderID != nil {
                Text("Disconnected").font(.caption).foregroundStyle(.secondary)
                    .padding(.leading, ConnectionHeader.nameOffset)
            }
        }
        .selectionDisabled()
        .textCase(nil)
        .listRowInsets(.vertical, 1)
        .help(Text(verbatim: name))
        .accessibilityValue("Disconnected")
        .reorderTarget(orderID ?? name)
        .contextMenu {
            Button("Connect", action: connect)
            RemoveConnectionButton(name: name, disconnects: false)
        }
    }
}

/// A word about a connection with its symbol and color: the color never says it alone.
struct ConnectionTag {
    let title: String
    /// The word in short, as it shows: "Prod".
    let short: String
    let symbol: String
    let color: Color
}

extension ConnectionTag {
    init(_ environment: KubeEnvironment) {
        self.init(title: environment.title, short: environment.short, symbol: environment.symbol, color: environment.color)
    }

    /// What a connection's name says it is — "ru - mongo prod" — or else its address, as clusters are told apart
    /// (the user, 2026-12-17: the databases' too); nil when neither says it plainly.
    init?(name: String, place: String?) {
        guard let environment = KubeEnvironment.classify(name) ?? place.flatMap(KubeEnvironment.classify) else { return nil }
        self.init(environment)
    }
}
