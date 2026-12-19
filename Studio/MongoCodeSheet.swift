import AppKit
import Databases
import StudioArt
import SwiftUI

/// The query bar's find or the pipeline as a program for a driver, as mongo-compass's Export to Language shows it:
/// the language picked above, the code below, to copy or save.
struct MongoCodeSheet: View {
    let source: MongoCodeExport.Source
    let database: String
    let collection: String
    let uri: String
    let close: () -> Void

    @AppStorage("MongoExportLanguage") private var language = MongoCodeExport.Language.python
    @State private var copied = false
    @State private var saveError: String?

    private var result: Result<String, Error> {
        Result { try MongoCodeExport.code(language, source, database: database, collection: collection, uri: uri) }
    }

    private var isPipeline: Bool {
        if case .pipeline = source { true } else { false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isPipeline ? "Export the Pipeline to a Language" : "Export the Query to a Language").font(.headline)
                    Text(verbatim: "\(database).\(collection)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Language", selection: $language) {
                    ForEach(MongoCodeExport.Language.allCases) { language in
                        Text(verbatim: language.title).tag(language)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            .padding(16)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch result {
            case .success(let text):
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: text)
                        .font(.code())
                        .textSelection(.enabled)
                        .fixedSize()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(14)
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            case .failure(let error):
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(20)
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack(spacing: 8) {
                if let saveError {
                    Label(saveError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text("The connection string goes in without its password.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(copied ? "Copied" : "Copy") { copy() }
                    .disabled((try? result.get()) == nil)
                Button("Save…") { save() }
                    .disabled((try? result.get()) == nil)
                Button("Done", action: close)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 760, height: 560)
        .onChange(of: language) {
            copied = false
            saveError = nil
        }
    }

    private func copy() {
        guard let text = try? result.get() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
    }

    private func save() {
        guard let text = try? result.get() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = language.fileName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}
