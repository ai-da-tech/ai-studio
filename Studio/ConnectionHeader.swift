import Kube
import StudioArt
import SwiftUI

/// Keep connection headers at normal row spacing, even when every connection is collapsed.
struct ConnectionSection<Content: View, Header: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let header: () -> Header

    var body: some View {
        header()
            .selectionDisabled()
            .listRowInsets(.vertical, 1)
        content()
    }
}

/// The head of a connection in the Databases sidebar, on one line: its name, then where it is
/// (`user@host:port/database`) in grey, what it is (engine, version) on hover, and a button that connects again.
/// One look for every kind of database.
struct ConnectionHeader: View {
    /// Its icon's size: the rows' under it, so the connection's icon is no smaller than what it holds (it was 15, a
    /// size smaller, 2026-12-15) — and no larger: the rows are drawn as the file tree's since 2026-12-17.
    static let iconSize: CGFloat = NavigatorLabelStyle.symbolSize
    /// The room the icon takes: the rows', so the connection's name starts where their names do. With the gap after
    /// it (`iconGap` short of the header's own spacing) it is the rows' icon box and spacing.
    static let iconWidth: CGFloat = NavigatorLabelStyle.iconBox
    /// Taken off the header's spacing after the icon, which is 5 where the rows' is 4.
    static let iconGap: CGFloat = NavigatorLabelStyle.spacing - 5
    /// The chevron's width with its spacing, close to the icon. Inside the header: moved out into the list's margin
    /// (to stand the icon in the rows' column, 0.5.29) it drew there but took no clicks — the list gives a header's
    /// clicks only within its row — and no connection opened (the user, 2026-12-15).
    static let chevronRoom: CGFloat = 12
    /// Where the name starts in the header: the chevron's room when it folds, then the icon and the gaps around it.
    static func nameOffset(folds: Bool) -> CGFloat {
        (folds ? 10 + (chevronRoom - 15) + 5 : 0) + iconWidth + iconGap + 5
    }

    /// The least of where it is that's shown cut; less is left out.
    static let shortestPlace: CGFloat = 48

    let icon: String
    let name: String
    var details: [String?] = []
    var help: LocalizedStringKey = "Connect again"
    /// Why the connection can't be reached: the header dims, says it in short in place of the address, and the
    /// whole message shows on hover — no line of its own under it.
    var problem: String?
    /// Whether what is under the header shows; a chevron before the icon folds it when given.
    var isExpanded: Binding<Bool>?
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

    var body: some View {
        let shown = details.compactMap { $0 }.filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if let isExpanded {
                    Button {
                        withAnimation(.snappy) { isExpanded.wrappedValue.toggle() }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                            .frame(width: 10)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help(isExpanded.wrappedValue ? "Hide" : "Show")
                    .padding(.trailing, Self.chevronRoom - 15)
                }
                // Dragged by its icon and name, into another place among the connections.
                HStack(spacing: 5) {
                // No smaller than the icons of the rows under it: the connection holds them.
                Image(systemName: icon)
                    .font(.system(size: Self.iconSize))
                    .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .frame(width: Self.iconWidth)
                    .padding(.trailing, Self.iconGap)
                // The size of the rows under it, as the left sidebar's project names are.
                Text(verbatim: name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(problem == nil ? .primary : .secondary)
                    .lineLimit(separateDetails ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    // Names that differ at the end (…-preprod, …-prod) stay told apart when cut.
                    .truncationMode(.middle)
                    .layoutPriority(1)
                // Its state right after the name, as Servers has its hosts': green connected, red not (the user,
                // 2026-12-13: a red dot at the line's far end, its reason only on hover).
                Circle()
                    .fill(problem == nil ? StudioColor.success : StudioColor.failure)
                    .frame(width: 8, height: 8)
                    .help(problem == nil ? Text("Connection open") : Text(verbatim: problem ?? ""))
                    .accessibilityLabel(problem == nil ? Text("Connection open") : Text("Connection failed"))
                if let tag = tag ?? ConnectionTag(name: name, place: shown.last) {
                    // Short, so the name keeps its room; the whole word on hover and for VoiceOver.
                    HStack(spacing: 3) {
                        Image(systemName: tag.symbol).symbolRenderingMode(.monochrome).imageScale(.small)
                        Text(verbatim: tag.short)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tag.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(tag.color.opacity(0.16), in: Capsule())
                    .fixedSize()
                    .help(Text(verbatim: tag.title))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: tag.title))
                }
                if !separateDetails, let place = shown.last {
                    // Whole, cut in the middle while enough is left to read, or not at all: a lone "v" of a cluster's
                    // version told nothing (lime's long cluster names, 2026-12-17). Whole on hover.
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: place)
                        Text(verbatim: place)
                            .truncationMode(.middle)
                            .frame(idealWidth: Self.shortestPlace, alignment: .leading)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(Text(verbatim: place))
                    .accessibilityLabel(Text(verbatim: place))
                }
                }
                // A click on the icon or name opens it, as the chevron does.
                .reorderHandle(orderID ?? name, click: isExpanded.map { expanded in { withAnimation(.snappy) { expanded.wrappedValue.toggle() } } })
                Spacer(minLength: 2)
                Button(action: reload) {
                    // As tall as the name: a taller button spread the headers apart (the user, 2026-12-17).
                    Image(systemName: "arrow.clockwise").font(.callout)
                        .frame(width: 24, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(help)
                .accessibilityLabel(help)
            }
            if separateDetails, let version = shown.last {
                Text(verbatim: version)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, Self.nameOffset(folds: isExpanded != nil))
            }
            // Why it can't be reached, readable under it rather than only on hover.
            if let problem {
                Text(verbatim: ConnectionProblem.short(problem))
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .lineLimit(2)
                    .padding(.leading, Self.nameOffset(folds: isExpanded != nil))
            }
        }
        .help(Text(verbatim: ([name] + shown + [problem].compactMap { $0 }).joined(separator: "\n")))
        .textCase(nil)
        .padding(.vertical, 1)
        .padding(.trailing, 8)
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
        ConnectionSection {
            EmptyView()
        } header: {
            HStack(spacing: 5) {
                // Where the others' chevron is, so the icons and names line up.
                Color.clear.frame(width: ConnectionHeader.chevronRoom - 5, height: 1)
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: ConnectionHeader.iconSize))
                        .foregroundStyle(.tertiary)
                        .frame(width: ConnectionHeader.iconWidth)
                        .padding(.trailing, ConnectionHeader.iconGap)
                    Text(verbatim: name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("Disconnected")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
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
            .textCase(nil)
            .padding(.vertical, 1)
            // The panel's edge cut Connect off: the list gives a section's head its whole width.
            .padding(.trailing, 8)
            .reorderTarget(orderID ?? name)
            .contextMenu {
                Button("Connect", action: connect)
                RemoveConnectionButton(name: name, disconnects: false)
            }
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
