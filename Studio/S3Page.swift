import AppKit
import Observation
import S3
import StudioArt
import SwiftUI

/// One S3 of the project — AWS or storage speaking S3 — reached with its MCP server's key: its buckets, and each
/// bucket's place and what's picked in it, kept while the user goes between them.
@MainActor
@Observable
final class S3Browser {
    enum State { case connecting, connected, failed(String) }

    let entry: ProjectMCP.StorageConnection
    let client: S3Client
    private(set) var state = State.connecting
    private(set) var buckets: [S3Bucket] = []
    private var opened: [String: S3BucketState] = [:]

    init(_ entry: ProjectMCP.StorageConnection) {
        self.entry = entry
        client = S3Client(entry.connection)
    }

    var name: String { entry.name }
    var readOnly: Bool { entry.readOnly }

    func connect() async {
        state = .connecting
        do {
            buckets = try await client.buckets().sorted { $0.name < $1.name }
            state = .connected
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func reload() async {
        opened = [:]
        await connect()
    }

    func bucket(_ name: String) -> S3BucketState {
        if let state = opened[name] { return state }
        let state = S3BucketState(browser: self, bucket: name)
        opened[name] = state
        return state
    }
}

/// Where the user is in a bucket — a prefix, read a thousand keys at a time — and the object picked there.
@MainActor
@Observable
final class S3BucketState {
    struct Detail {
        let key: String
        var info: S3ObjectInfo?
        var text: String?
        var image: NSImage?
        var note: String?
    }

    let browser: S3Browser
    let bucket: String
    private(set) var prefix = ""
    private(set) var entries: [S3Entry] = []
    private(set) var next: String?
    private(set) var isLoading = false
    private(set) var error: String?
    var filter = ""
    var picked: Set<String> = []
    private(set) var detail: Detail?
    var problem: String?
    private(set) var busy: String?
    private var started = false
    private var reading: Task<Void, Never>?

    init(browser: S3Browser, bucket: String) {
        self.browser = browser
        self.bucket = bucket
    }

    private var client: S3Client { browser.client }

    var shown: [S3Entry] {
        let filter = filter.trimmingCharacters(in: .whitespaces)
        return filter.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    /// The prefix's parts, for the path bar: each with the prefix that opens it.
    var crumbs: [(name: String, prefix: String)] {
        var built = ""
        return prefix.split(separator: "/").map { part in
            built += part + "/"
            return (String(part), built)
        }
    }

    func start() async {
        guard !started else { return }
        started = true
        await open("")
        #if DEBUG
        // `-StudioS3Pick folder/key` opens the key's folder and shows it, for screenshots.
        if let key = UserDefaults.standard.string(forKey: "StudioS3Pick") {
            let folder = key.split(separator: "/").dropLast().map { $0 + "/" }.joined()
            await open(folder)
            picked = [key]
            show(entries.first { $0.key == key })
        }
        #endif
    }

    func open(_ prefix: String) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await client.list(bucket: bucket, prefix: prefix)
            self.prefix = prefix
            entries = page.entries
            next = page.next
            picked = []
            detail = nil
            filter = ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func reload() async { await open(prefix) }

    func up() async {
        var parts = prefix.split(separator: "/")
        guard !parts.isEmpty else { return }
        parts.removeLast()
        await open(parts.isEmpty ? "" : parts.joined(separator: "/") + "/")
    }

    func more() async {
        guard let next, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await client.list(bucket: bucket, prefix: prefix, after: next)
            entries += page.entries
            self.next = page.next
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A folder opens; an object shows its headers, and its start when it's text or a picture.
    func activate(_ entry: S3Entry) async {
        if entry.isFolder {
            await open(entry.key)
        } else {
            show(entry)
        }
    }

    func show(_ entry: S3Entry?) {
        reading?.cancel()
        guard let entry, !entry.isFolder else {
            detail = nil
            return
        }
        detail = Detail(key: entry.key)
        let client = client
        let bucket = bucket
        reading = Task {
            do {
                let info = try await client.info(bucket: bucket, key: entry.key)
                guard !Task.isCancelled else { return }
                detail?.info = info
                let type = info.contentType ?? ""
                if type.hasPrefix("image/"), info.size <= 20_000_000 {
                    let data = try await client.head(bucket: bucket, key: entry.key, bytes: Int(info.size))
                    if !Task.isCancelled { detail?.image = NSImage(data: data) }
                } else if info.size > 0 {
                    let data = try await client.head(bucket: bucket, key: entry.key, bytes: 256_000)
                    guard !Task.isCancelled else { return }
                    if let text = Self.text(data) {
                        detail?.text = text
                        if info.size > Int64(data.count) { detail?.note = String(localized: "The first 256 KB.") }
                    } else {
                        detail?.note = String(localized: "Not text: download it.")
                    }
                }
            } catch {
                if !Task.isCancelled { detail?.note = error.localizedDescription }
            }
        }
    }

    /// UTF-8 text, allowing a character cut at the end of the bytes read; nil for anything binary.
    static func text(_ data: Data) -> String? {
        guard !data.prefix(8000).contains(0) else { return nil }
        for cut in 0...3 where data.count >= cut {
            if let text = String(data: data.dropLast(cut), encoding: .utf8) { return text }
        }
        return nil
    }

    func upload(_ files: [URL]) async {
        await change(String(localized: "Uploading…")) { state in
            for file in files { try await state.client.upload(file, bucket: state.bucket, key: state.prefix + file.lastPathComponent) }
        }
    }

    func makeFolder(_ name: String) async {
        let name = name.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !name.isEmpty else { return }
        await change(nil) { state in try await state.client.makeFolder(bucket: state.bucket, key: state.prefix + name + "/") }
    }

    /// The picked keys, a folder with every key under it; how many objects that is comes first, for the question.
    func keysToDelete(_ picked: Set<String>) async throws -> [String] {
        var keys: [String] = []
        for key in picked.sorted() {
            if key.hasSuffix("/") {
                keys += try await client.keys(bucket: bucket, under: key)
            } else {
                keys.append(key)
            }
        }
        return keys
    }

    func delete(_ keys: [String]) async {
        await change(String(localized: "Deleting…")) { state in try await state.client.delete(bucket: state.bucket, keys: keys) }
    }

    func download(_ entry: S3Entry, to destination: URL) async {
        busy = String(localized: "Downloading…")
        defer { busy = nil }
        do {
            try await client.download(bucket: bucket, key: entry.key, to: destination)
        } catch {
            problem = error.localizedDescription
        }
    }

    func copyLink(_ key: String) async {
        do {
            let link = try await client.link(bucket: bucket, key: key, expires: 3600)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link.absoluteString, forType: .string)
        } catch {
            problem = error.localizedDescription
        }
    }

    func copyPath(_ key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("s3://\(bucket)/\(key)", forType: .string)
    }

    private func change(_ doing: String?, _ work: (S3BucketState) async throws -> Void) async {
        busy = doing
        do {
            try await work(self)
        } catch {
            problem = error.localizedDescription
        }
        busy = nil
        await reload()
    }
}

/// An S3 in the sidebar: its buckets.
struct S3SidebarSection: View {
    let browser: S3Browser
    /// Whether what is under its header shows; folded with the chevron before its name, as a Mongo connection is.
    private var expanded: Binding<Bool> { NavigatorFolding.shared.binding("db", browser.name) }

    var body: some View {
        DisclosureGroup(isExpanded: expanded) {
            switch browser.state {
            case .connecting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Connecting…").foregroundStyle(.secondary)
                }
            case .failed:
                EmptyView()
            case .connected:
                if browser.buckets.isEmpty {
                    Text("No buckets").foregroundStyle(.secondary)
                }
                ForEach(browser.buckets) { bucket in
                    Label { Text(verbatim: bucket.name) } icon: { Image(systemName: "archivebox") }
                        .tag(DatabaseItem.s3(connection: browser.name, bucket: bucket.name))
                }
            }
        } label: {
            ConnectionHeader(icon: "externaldrive", name: browser.name, details: ["S3", browser.entry.connection.place],
                             status: {
                                 switch browser.state {
                                 case .connecting: .connecting
                                 case .connected: .connected
                                 case .failed(let message): .failed(message)
                                 }
                             }(), isExpanded: expanded) {
                Task { await browser.reload() }
            }
            .foldsWithTree(expanded)
        }
    }
}

/// A bucket: the path bar, what's under the prefix, and the picked object on the right.
struct S3BucketPage: View {
    @Bindable var state: S3BucketState
    @State private var order = [KeyPathComparator(\S3Entry.name)]
    @State private var newFolder: String?
    @State private var deleting: [String]?
    @State private var counting = false

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error {
                SQLProblem(text: error)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                RememberedSplit(storageKey: "S3DetailsShare", minLeading: 360, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: state.detail == nil) {
                    VStack(spacing: 0) {
                        table
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let detail = state.detail {
                        S3ObjectView(state: state, detail: detail)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .task { await state.start() }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
        .alert("New Folder", isPresented: Binding(get: { newFolder != nil }, set: { if !$0 { newFolder = nil } })) {
            TextField("Name", text: Binding(get: { newFolder ?? "" }, set: { newFolder = $0 }))
            Button("Create") {
                if let name = newFolder { Task { await state.makeFolder(name) } }
                newFolder = nil
            }
            Button("Cancel", role: .cancel) { newFolder = nil }
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                if let keys = deleting { Task { await state.delete(keys) } }
                deleting = nil
            }
        } message: {
            Text("Objects deleted from \(state.bucket) can't be brought back here, unless the bucket keeps versions.")
        }
    }

    private var deleteTitle: String {
        guard let keys = deleting else { return "" }
        let objects = keys.filter { !$0.hasSuffix("/") }.count
        if keys.count == 1, let key = keys.first { return String(localized: "Delete “\(key)”?") }
        return String(localized: "Delete \(objects) objects?")
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            Button { Task { await state.up() } } label: { Image(systemName: "arrow.up") }
                .help("Up a folder")
                .accessibilityLabel("Up a folder")
                .disabled(state.prefix.isEmpty)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    Button { Task { await state.open("") } } label: {
                        Label { Text(verbatim: state.bucket) } icon: { Image(systemName: "archivebox") }
                    }
                    ForEach(state.crumbs, id: \.prefix) { crumb in
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        Button { Task { await state.open(crumb.prefix) } } label: { Text(verbatim: crumb.name) }
                    }
                }
                .font(.callout)
            }
            TextField("Filter", text: $state.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            if state.isLoading || state.busy != nil || counting {
                ProgressView().controlSize(.mini)
                if let busy = state.busy { Text(verbatim: busy).font(.caption).foregroundStyle(.secondary) }
            }
            Button { Task { await state.reload() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if state.browser.readOnly {
                ReadOnlyBadge(help: "The project's S3 server is kept to reading, so this page doesn't write either.")
            } else {
                Divider().frame(height: 16)
                Button { newFolder = "" } label: { Image(systemName: "folder.badge.plus") }
                    .help("New Folder…")
                    .accessibilityLabel("New Folder…")
                Button(action: upload) { Image(systemName: "square.and.arrow.up") }
                    .help("Upload Files…")
                    .accessibilityLabel("Upload Files…")
            }
            Button(action: download) { Image(systemName: "square.and.arrow.down") }
                .help("Download…")
                .accessibilityLabel("Download…")
                .disabled(pickedObject == nil)
            if !state.browser.readOnly {
                Button { askToDelete(state.picked) } label: { Image(systemName: "trash") }
                    .help("Delete…")
                    .accessibilityLabel("Delete…")
                    .disabled(state.picked.isEmpty || counting)
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var pickedObject: S3Entry? {
        guard state.picked.count == 1 else { return nil }
        return state.entries.first { state.picked.contains($0.id) && !$0.isFolder }
    }

    private var table: some View {
        // Folders stay first, whatever the order.
        let shown = state.shown.sorted(using: order)
        let rows = shown.filter(\.isFolder) + shown.filter { !$0.isFolder }
        return Table(rows, selection: $state.picked, sortOrder: $order) {
            TableColumn("Name", value: \.name) { entry in
                Label {
                    Text(verbatim: entry.name)
                } icon: {
                    Image(systemName: entry.isFolder ? "folder.fill" : "doc")
                        .foregroundStyle(entry.isFolder ? StudioColor.accent : .secondary)
                }
                // The next page as the end comes into view, with no button to press.
                .onAppear {
                    if entry.id == rows.last?.id, state.next != nil, !state.isLoading { Task { await state.more() } }
                }
            }
            .width(min: 160, ideal: 320)
            TableColumn("Size", value: \.size) { entry in
                Text(verbatim: entry.isFolder ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Modified") { entry in
                Text(verbatim: entry.modified?.formatted(date: .abbreviated, time: .shortened) ?? "")
                    .foregroundStyle(.secondary)
            }
            .width(min: 100, ideal: 150)
        }
        .onChange(of: state.picked) { _, picked in
            let entry = picked.count == 1 ? state.entries.first { picked.contains($0.id) } : nil
            if entry?.key != state.detail?.key { state.show(entry) }
        }
        .contextMenu(forSelectionType: S3Entry.ID.self) { keys in
            if keys.count == 1, let entry = state.entries.first(where: { keys.contains($0.id) }) {
                Button(entry.isFolder ? "Open" : "Show") { Task { await state.activate(entry) } }
                if !entry.isFolder {
                    Button("Copy Link for an Hour") { Task { await state.copyLink(entry.key) } }
                }
                Button("Copy S3 Path") { state.copyPath(entry.key) }
            }
            if !keys.isEmpty, !state.browser.readOnly {
                Divider()
                Button("Delete…", role: .destructive) { askToDelete(keys) }
            }
        } primaryAction: { keys in
            if let entry = state.entries.first(where: { keys.contains($0.id) }) { Task { await state.activate(entry) } }
        }
        .overlay {
            if state.entries.isEmpty, !state.isLoading {
                note(state.prefix.isEmpty ? "The bucket is empty." : "The folder is empty.")
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("\(state.entries.count) shown")
            if state.isLoading, !state.entries.isEmpty { ProgressView().controlSize(.mini) }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 22)
    }

    /// Folders are counted first, so the question says how many objects go.
    private func askToDelete(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        counting = true
        Task {
            defer { counting = false }
            do {
                deleting = try await state.keysToDelete(keys)
            } catch {
                state.problem = error.localizedDescription
            }
        }
    }

    private func upload() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = String(localized: "Files to upload to s3://\(state.bucket)/\(state.prefix)")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        let taken = urls.map(\.lastPathComponent).filter { name in state.entries.contains { !$0.isFolder && $0.name == name } }
        if !taken.isEmpty {
            let alert = NSAlert()
            alert.messageText = String(localized: "Replace \(taken.joined(separator: ", ")) in the bucket?")
            alert.addButton(withTitle: String(localized: "Replace"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { await state.upload(urls) }
    }

    private func download() {
        guard let entry = pickedObject else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await state.download(entry, to: url) }
    }
}

/// The picked object: its headers and metadata, and its start when it's text or a picture.
private struct S3ObjectView: View {
    let state: S3BucketState
    let detail: S3BucketState.Detail

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: detail.key.split(separator: "/").last.map(String.init) ?? detail.key)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button { Task { await state.copyLink(detail.key) } } label: { Image(systemName: "link") }
                    .help("Copy Link for an Hour")
                    .accessibilityLabel("Copy Link for an Hour")
                Button { state.picked = [] } label: { Image(systemName: "xmark") }
                    .help("Close")
                    .accessibilityLabel("Close")
            }
            .buttonStyle(.borderless)
            .padding(8)
            if let info = detail.info {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    row("Key", detail.key)
                    row("Type", info.contentType ?? "")
                    row("Size", ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file))
                    row("Modified", info.modified?.formatted(date: .abbreviated, time: .standard) ?? "")
                    row("ETag", info.etag ?? "")
                    if let storage = info.storageClass { row("Storage Class", storage) }
                    ForEach(info.metadata.keys.sorted(), id: \.self) { key in
                        GridRow {
                            Text(verbatim: key).foregroundStyle(.secondary)
                            Text(verbatim: info.metadata[key] ?? "").textSelection(.enabled)
                        }
                    }
                }
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            } else if detail.note == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let image = detail.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(10)
            } else if let text = detail.text {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: text)
                        .font(.code(-1))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
            } else {
                Spacer()
            }
            if let note = detail.note {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
    }

    /// A header's row; one S3 didn't send isn't shown.
    @ViewBuilder private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        if !value.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary)
                Text(verbatim: value).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            }
        }
    }
}
