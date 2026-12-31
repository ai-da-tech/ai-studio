import ApplicationServices
import BuiltinTools
import SwiftUI
import UniformTypeIdentifiers

private struct InspectionRecord: Identifiable, Encodable {
    let id = UUID()
    let date = Date()
    let name: String
    var mobile: MobilePackage?
    var binary: AppInspection?
    var bundle: AppBundleReport?
    var usage: AppRuntime?
    var windows: [AppWindowSnapshot]?

    var application: NSRunningApplication?
    var source: URL?
    var decodedManifest: String?
    var elf: String?
    var wasm: String?
    var machO: AppMachO?

    private enum CodingKeys: String, CodingKey {
        case id, date, name, mobile, binary, bundle, usage, windows, elf, wasm, machO
    }

    var json: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

struct AppInspectionView: View {
    @State private var history: [InspectionRecord] = []
    @State private var selected: UUID?
    @State private var loading = false
    @State private var failure: LocalizedStringKey?
    @State private var running = NSWorkspace.shared.runningApplications
    @State private var reportError = false
    @State private var search = ""
    @State private var trusted = AXIsProcessTrusted()
    @State private var copied = false

    private var current: InspectionRecord? { history.first { $0.id == selected } }

    var body: some View {
        HStack(spacing: 0) {
            if !history.isEmpty {
                sidebar
                Divider()
            }
            VStack(spacing: 0) {
                if let current {
                    HStack(spacing: 10) {
                        if let icon = current.application?.icon {
                            Image(nsImage: icon).resizable().frame(width: 36, height: 36)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: current.name).font(.title2.bold()).lineLimit(1)
                            Text(current.date, style: .time).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let target = current.application, !target.isTerminated {
                            Button { sample(target) } label: {
                                Label("Refresh Usage", systemImage: "arrow.clockwise")
                            }.labelStyle(.iconOnly).help("Refresh Usage")
                            if trusted {
                                Button { sample(target, readWindows: true) } label: {
                                    Label("Read Windows", systemImage: "macwindow.on.rectangle")
                                }
                            }
                            Divider().frame(height: 20)
                        }
                        Button {
                            guard let json = current.json else { reportError = true; return }
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(json, forType: .string)
                            reportError = !copied
                        } label: {
                            Label(copied ? "Copied" : "Copy Report", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }.labelStyle(.iconOnly).help("Copy Report")
                        Button { save(current) } label: {
                            Label("Save JSON Report…", systemImage: "square.and.arrow.down")
                        }.labelStyle(.iconOnly).help("Save JSON Report…")
                    }.buttonStyle(.borderless).padding(.horizontal, 20).padding(.vertical, 14)
                    Divider()
                    ScrollView {
                        details(current)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(20)
                            .textSelection(.enabled)
                    }.id(current.id)
                } else if loading {
                    ProgressView()
                } else {
                    picker
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 780, minHeight: 420)
        .onAppear { trusted = AXIsProcessTrusted() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            trusted = AXIsProcessTrusted()
        }
        .onChange(of: selected) { copied = false }
        .alert("Couldn’t export the report", isPresented: $reportError) {}
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { running = $0 }
    }

    private var picker: some View {
        let apps = running.filter {
            $0.activationPolicy == .regular && (search.isEmpty || verbatimName($0).localizedCaseInsensitiveContains(search))
        }.sorted { verbatimName($0).localizedStandardCompare(verbatimName($1)) == .orderedAscending }
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                Button(action: choose) {
                    HStack(spacing: 16) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 26, weight: .medium)).foregroundStyle(.white)
                            .frame(width: 54, height: 54)
                            .background(LinearGradient(colors: [.indigo, .blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                                        in: RoundedRectangle(cornerRadius: 14))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Choose Application…").font(.title2.bold())
                            Text("Inspect a macOS app, Android APK, iOS IPA, ELF file or WebAssembly module without launching it.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(20).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.accentColor.opacity(0.2)))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                HStack {
                    Text("Running Applications").font(.title3.bold())
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Name or PID", text: $search).textFieldStyle(.plain)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: 180)
                    .background(.quaternary.opacity(0.5), in: Capsule())
                }
                if apps.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
                    ForEach(apps, id: \.processIdentifier) { app in
                        Button { sample(app) } label: {
                            HStack(spacing: 12) {
                                if let icon = app.icon {
                                    Image(nsImage: icon).resizable().frame(width: 40, height: 40)
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: app.localizedName ?? "—").font(.headline).lineLimit(1)
                                    Text(verbatim: "PID " + String(app.processIdentifier))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .padding(14).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 13))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(maxWidth: 840).padding(26).frame(maxWidth: .infinity)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                selected = nil
                failure = nil
                search = ""
            } label: {
                Label("New Inspection", systemImage: "plus").frame(maxWidth: .infinity)
            }.controlSize(.large).buttonStyle(.borderedProminent)
            Divider()
            HStack {
                Text("Inspection History").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    search = ""
                    history.removeAll()
                    selected = nil
                    failure = nil
                } label: {
                    Label("Clear History", systemImage: "trash")
                }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Clear History").disabled(history.isEmpty)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(history) { item in
                        Button {
                            selected = item.id
                            failure = nil
                        } label: {
                            HStack(spacing: 10) {
                                if let icon = item.application?.icon {
                                    Image(nsImage: icon).resizable().frame(width: 30, height: 30)
                                } else {
                                    Image(systemName: "shippingbox").foregroundStyle(Color.accentColor).frame(width: 30)
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: item.name).fontWeight(.medium).lineLimit(1)
                                    Text(verbatim: item.date.formatted(date: .omitted, time: .standard))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(9).contentShape(Rectangle())
                            .background(selected == item.id ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(14).frame(width: 245).background(.bar).disabled(loading)
    }

    private func verbatimName(_ app: NSRunningApplication) -> String {
        "\(app.localizedName ?? "") (\(app.processIdentifier))"
    }

    private func metric(_ title: LocalizedStringKey, _ value: String, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).foregroundStyle(.secondary).font(.callout)
            Text(verbatim: value).font(.title2.weight(.semibold)).monospacedDigit()
        }
        .lineLimit(1).minimumScaleFactor(0.75)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    private func details(_ item: InspectionRecord) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let code = item.wasm ?? item.elf { section("Function pseudocode", code) }
            if let mobile = item.mobile {
                Label(mobile.platform, systemImage: "smartphone").font(.title2.bold())
                Text(verbatim: mobile.manifest).font(.body.monospaced()).textSelection(.enabled)
                if mobile.manifestDetails.isEmpty {
                    Text("Manifest details unavailable. APK inspection requires Android SDK Build Tools.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    components("Manifest details", mobile.manifestDetails)
                }
                if let text = item.decodedManifest {
                    DisclosureGroup("Decoded manifest") {
                        ScrollView([.vertical, .horizontal]) {
                            Text(verbatim: text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        }.frame(height: 300)
                    }.id(item.id)
                } else if let url = item.source {
                    Button("Decode manifest") {
                        loading = true
                        failure = nil
                        Task {
                            defer { loading = false }
                            do {
                                let text = try await mobile.decodedManifest(at: url)
                                guard let index = history.firstIndex(where: { $0.id == item.id }) else { return }
                                history[index].decodedManifest = text
                            } catch {
                                failure = "Couldn’t decode the manifest."
                            }
                        }
                    }.disabled(loading)
                }
                if loading { ProgressView().controlSize(.small) }
                if let failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                components("Native libraries and frameworks", mobile.libraries)
                components("DEX files and app extensions", mobile.modules)
            }
            if let bundle = item.bundle {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                    GridRow { Text("Bundle ID").foregroundStyle(.secondary); Text(verbatim: bundle.identifier ?? "—") }
                    GridRow { Text("Bundle version").foregroundStyle(.secondary); Text(verbatim: [bundle.version, bundle.build].compactMap { $0 }.joined(separator: " · ")) }
                    if let minimum = bundle.minimumSystem {
                        GridRow { Text("Minimum macOS").foregroundStyle(.secondary); Text(verbatim: minimum) }
                    }
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                components("JavaScript and .NET manifests", bundle.manifests)
                components("Embedded frameworks", bundle.frameworks)
                components("Bundle plug-ins", bundle.plugins)
                components("XPC services", bundle.services)
            }
            if let report = item.binary {
                Text(verbatim: report.executable)
                if let analysis = item.machO {
                    MachOInventoryView(report: analysis, source: item.source)
                } else if let url = item.source {
                    Button {
                        analyze(url, id: item.id)
                    } label: {
                        Label("Analyze Mach-O Symbols", systemImage: "list.bullet.rectangle")
                    }.buttonStyle(.borderedProminent).disabled(loading)
                    if loading { ProgressView().controlSize(.small) }
                    if let failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                section("Executable format", report.binary)
                section("Signing details", report.signing)
                section("Linked libraries", report.libraries)
            }
            if let usage = item.usage {
                HStack(spacing: 10) {
                    metric("PID", String(usage.pid), "number")
                    metric("CPU", usage.cpuPercent.formatted() + "%", "cpu")
                    metric("Resident Memory", ByteCountFormatter.string(fromByteCount: usage.residentBytes, countStyle: .memory), "memorychip")
                }
                HStack(spacing: 10) {
                    metric("Parent process ID", String(usage.parentPID), "arrow.turn.up.left")
                    metric("Process uptime", usage.elapsed, "clock")
                }
            }
            if let url = item.application?.bundleURL, url.pathExtension.lowercased() == "app" {
                Button { inspect(url) } label: {
                    Label("Inspect Application Bundle", systemImage: "shippingbox")
                }
            }
            if !trusted, let app = item.application, !app.isTerminated {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lock.shield").font(.title2).foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Window access").font(.headline)
                        Text("Allow Accessibility access for this app to inspect windows and controls.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        VStack(alignment: .leading, spacing: 8) {
                            Button("Request Access") {
                                trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                            }
                            .buttonStyle(.borderedProminent)
                            Button("Open Accessibility Settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }.controlSize(.small)
                    }
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
            if let windows = item.windows {
                if windows.isEmpty { Text("No windows found") }
                ForEach(windows.indices, id: \.self) { index in
                    let window = windows[index]
                    DisclosureGroup {
                        Text(verbatim: window.tree).font(.system(.callout, design: .monospaced))
                    } label: {
                        Label("#\(index + 1)  " + window.title, systemImage: "macwindow").font(.headline)
                    }
                    .padding(12).background(.background, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    @ViewBuilder private func components(_ title: LocalizedStringKey, _ names: [String]) -> some View {
        if !names.isEmpty {
            DisclosureGroup {
                Text(verbatim: names.joined(separator: "\n")).font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            } label: {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Text(verbatim: String(names.count)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(12).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func section(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            Text(verbatim: text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.system(.callout, design: .monospaced)).lineSpacing(3)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func capture(readWindows: Bool = false, _ operation: @escaping @MainActor () async throws -> InspectionRecord) {
        loading = true
        selected = nil
        failure = nil
        Task {
            defer { loading = false }
            do {
                let item = try await operation()
                history.insert(item, at: 0)
                if history.count > 20 { history.removeLast() }
                selected = item.id
            } catch {
                failure = !readWindows || AXIsProcessTrusted() ? "Couldn’t inspect this application" : "Check the application and allow Accessibility access to read windows."
            }
        }
    }

    private func sample(_ app: NSRunningApplication, readWindows: Bool = false) {
        trusted = AXIsProcessTrusted()
        guard !readWindows || trusted else { return }
        capture(readWindows: readWindows) {
            guard !app.isTerminated else { throw CocoaError(.fileNoSuchFile) }
            let pid = app.processIdentifier
            let usage = try await AppRuntime.sample(pid: pid)
            let windows = readWindows ? try await AppRuntime.windows(pid: pid) : nil
            guard !app.isTerminated else { throw CocoaError(.fileNoSuchFile) }
            return InspectionRecord(name: app.localizedName ?? String(pid), usage: usage, windows: windows, application: app)
        }
    }

    private func save(_ item: InspectionRecord) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Inspection-\(item.id).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let json = item.json else { reportError = true; return }
        do {
            try json.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            reportError = true
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle] + ["apk", "ipa", "wasm", "elf", "so", "o"].compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = URL(filePath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        inspect(url)
    }

    private func analyze(_ url: URL, id: UUID) {
        loading = true
        failure = nil
        Task {
            defer { loading = false }
            do {
                let report = try await AppMachO.inspect(url)
                guard let index = history.firstIndex(where: { $0.id == id }) else { return }
                history[index].machO = report
                copied = false
            } catch {
                failure = "Couldn’t read Mach-O data. Check the app and Xcode command line tools."
            }
        }
    }

    private func inspect(_ url: URL) {
        capture {
            if ["elf", "so", "o"].contains(url.pathExtension.lowercased()) {
                let code = try await ELFInspection.pseudocode(in: url)
                return InspectionRecord(name: url.lastPathComponent, source: url, elf: code)
            }
            if url.pathExtension.lowercased() == "wasm" {
                let code = try await Task.detached { try WebAssembly.pseudocode(in: url) }.value
                return InspectionRecord(name: url.lastPathComponent, source: url, wasm: code)
            }
            if ["ipa", "apk"].contains(url.pathExtension.lowercased()) {
                let mobile = try await MobilePackage.inspect(url)
                return InspectionRecord(name: url.lastPathComponent, mobile: mobile, source: url)
            }
            let binary = try await AppInspection.inspect(url)
            let bundle = await Task.detached { try? AppBundleReport.inspect(url) }.value
            return InspectionRecord(name: url.lastPathComponent, binary: binary, bundle: bundle, source: url)
        }
    }
}

private struct MachOInventoryView: View {
    let report: AppMachO
    let source: URL?
    @State private var function: String?
    @State private var pseudocode: String?
    @State private var decoding = false
    @State private var readFailed = false
    @State private var query = ""
    @State private var offset = 0
    private let pageSize = 50

    var body: some View {
        let matches = report.matching(query)
        VStack(alignment: .leading, spacing: 12) {
            DisclosureGroup("Segments and sections") {
                Text(verbatim: report.layout).font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
            Divider()
            HStack {
                Label("Global symbols", systemImage: "curlybraces").font(.headline)
                Spacer()
                Text(verbatim: String(matches.count)).monospacedDigit().foregroundStyle(.secondary)
            }
            if report.incomplete {
                Label("Output truncated. Search covers only the loaded symbols.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            TextField("Filter by symbol, library or architecture", text: $query)
                .textFieldStyle(.roundedBorder).onChange(of: query) { offset = 0 }
            if matches.isEmpty {
                Text("No matching symbols").foregroundStyle(.secondary)
            } else {
                if let function {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Function pseudocode", systemImage: "chevron.left.forwardslash.chevron.right").font(.headline)
                            Spacer()
                            Button("Close") { self.function = nil }.disabled(decoding)
                        }
                        Text(verbatim: function).font(.system(.caption, design: .monospaced))
                        if decoding {
                            ProgressView().controlSize(.small)
                        } else if let pseudocode {
                            Text(verbatim: pseudocode).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            Text("Argument names and unsigned types are inferred.").font(.caption).foregroundStyle(.secondary)
                        } else if readFailed {
                            Text("Couldn’t read the executable.")
                        } else {
                            Text("Unsupported instructions or incomplete function.")
                        }
                    }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                }
                ForEach(Array(matches.dropFirst(offset).prefix(pageSize).enumerated()), id: \.offset) { _, symbol in
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: (symbol.architecture.isEmpty ? "" : symbol.architecture + "  ") + symbol.entry)
                            .font(.system(.caption, design: .monospaced))
                        if let source, let name = symbol.functionName {
                            Spacer()
                            Button("Decompile") {
                                function = symbol.architecture + "  " + name
                                decoding = true
                                readFailed = false
                                pseudocode = nil
                                Task {
                                    defer { decoding = false }
                                    do { pseudocode = try await symbol.pseudocode(in: source) }
                                    catch { readFailed = true }
                                }
                            }.controlSize(.small).disabled(decoding)
                        }
                    }
                }
                if matches.count > pageSize {
                    HStack {
                        Button("Previous") { offset = max(0, offset - pageSize) }.disabled(offset == 0)
                        Spacer()
                        Text(verbatim: "\(offset + 1)–\(min(offset + pageSize, matches.count)) / \(matches.count)")
                            .monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Button("Next") { offset += pageSize }.disabled(offset + pageSize >= matches.count)
                    }
                }
            }
        }
        .padding(14).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }
}
