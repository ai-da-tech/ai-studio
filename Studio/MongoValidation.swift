import AppKit
import CodeEditing
import Databases
import Environments
import Observation
import StudioArt
import SwiftUI
import Terminals

// MARK: Validation

/// The collection's validation rules: read, written by hand or from the schema of a sample, checked against the
/// documents there, and saved with collMod after asking.
struct MongoValidationView: View {
    let browser: MongoBrowser
    @Bindable var state: MongoCollectionState
    let session: MongoSession
    @State private var asksToSave = false
    /// The editor opened on a collection without rules ("Write Rules").
    @State private var writes = false

    private var readOnly: Bool { browser.connection.readOnly }
    private var hasRules: Bool { !state.validation.validator.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if state.savedValidation == nil {
                if let error = state.error { MongoProblem(text: error) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            } else if !hasRules, !writes {
                empty
            } else {
                toolbar
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                // Not VSplitView: it can take more width than the page has and show its left part off the edge.
                RememberedSplit(storageKey: "MongoValidationEditorShare", minLeading: 90, minTrailing: 120, defaultFraction: 0.6, vertical: true) {
                    rules
                } trailing: {
                    editor
                }
                status
            }
        }
        .task { if state.savedValidation == nil { state.loadValidation(session) } }
        .confirmationDialog("Set these validation rules?", isPresented: $asksToSave) {
            Button("Save on “\(state.namespace)”") { state.saveValidation(session) }
        } message: {
            Text("From now on inserts and updates of \(state.namespace) are checked against them.")
        }
    }

    /// No rules yet: what they are for, and the two ways to start.
    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.shield").font(.system(size: 30)).foregroundStyle(.secondary)
            Text("No validation rules").font(.headline)
            Text("Any document goes into \(state.namespace). Rules check inserts and updates: the fields a document must have and their types. Generate them from a sample of the documents, or write them.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack {
                Button("Generate from Schema") { writes = true; state.generateValidation(session) }
                    .buttonStyle(.glassProminent)
                    .help("Write $jsonSchema rules from a sample of the documents: their fields, types and the fields all of them have")
                Button("Write Rules") { writes = true; state.validation.validator = "{\n  $jsonSchema: {\n    bsonType: 'object',\n    required: [],\n    properties: {}\n  }\n}" }
                    .disabled(readOnly)
            }
            if readOnly {
                Text("This connection is read-only: rules can be generated and checked against the documents, not saved.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = state.error { Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled) }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        FlowLayout(spacing: 6, centerVertically: true) {
            Picker("Level", selection: $state.validation.level) {
                Text(verbatim: "strict").tag("strict")
                Text(verbatim: "moderate").tag("moderate")
                Text(verbatim: "off").tag("off")
            }
            .fixedSize()
            .help("strict checks every insert and update; moderate leaves documents that already broke the rules alone")
            .disabled(readOnly)
            Picker("Action", selection: $state.validation.action) {
                Text(verbatim: "error").tag("error")
                Text(verbatim: "warn").tag("warn")
            }
            .fixedSize()
            .help("error turns a write away; warn lets it in and logs it")
            .disabled(readOnly)
            Button("Generate from Schema") { state.generateValidation(session) }
                .help("Write $jsonSchema rules from a sample of the documents: their fields, types and the fields all of them have")
            Button("Check Documents") { state.countFailing(session) }
                .help("Count the documents these rules would turn away")
            Button("Revert") { writes = false; state.loadValidation(session) }
                .disabled(state.savedValidation == state.validation)
            if !readOnly {
                Button("Save") { asksToSave = true }
                    .buttonStyle(.glassProminent)
                    .disabled(state.savedValidation == state.validation)
                    .help("Set these rules on the collection")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// The `$jsonSchema`'s rules field by field, read from the text as it is edited.
    @ViewBuilder private var rules: some View {
        let parsed = MongoSession.rules(of: state.validation.validator)
        if let parsed, !parsed.rules.isEmpty {
            VStack(spacing: 0) {
                Table(parsed.rules) {
                    TableColumn("Field") { rule in
                        Text(verbatim: rule.path).font(.code())
                    }
                    .width(min: 140, ideal: 220)
                    TableColumn("Type") { rule in
                        Text(verbatim: rule.types.isEmpty ? "—" : rule.types).foregroundStyle(rule.types.isEmpty ? .tertiary : .primary)
                    }
                    .width(min: 80, ideal: 130)
                    TableColumn("Required") { rule in
                        if rule.required { MongoBadge(text: String(localized: "required")) }
                    }
                    .width(80)
                    TableColumn("Rule") { rule in
                        Text(verbatim: rule.details.joined(separator: " · ")).foregroundStyle(.secondary).lineLimit(2).help(Text(verbatim: rule.details.joined(separator: "\n")))
                    }
                }
                .alternatingRowBackgrounds(.disabled)
                if parsed.hasExpression {
                    Text("Besides these fields the rules check a query expression: see the text below.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                }
            }
        } else {
            note(parsed == nil ? "The rules can't be read as a document yet." : "The rules are a query expression, without $jsonSchema fields: see the text below.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var editor: some View {
        if readOnly {
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: state.validation.validator)
                    .font(.code())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(12)
            }
            .background(.quaternary.opacity(0.2))
            .accessibilityLabel("Validator")
        } else {
            MongoPipelineEditor(text: $state.validation.validator, kind: .filter, fields: { [state] in state.completionFields })
                .padding(8)
                .background(.quaternary.opacity(0.2))
                .accessibilityLabel("Validator")
        }
    }

    private var status: some View {
        HStack {
            if let error = state.error {
                Text(verbatim: error).foregroundStyle(StudioColor.failure).textSelection(.enabled)
            } else if state.isRunning {
                ProgressView().controlSize(.small)
            } else if let failing = state.failing {
                Text(failing == 0 ? String(localized: "Every document passes these rules.") : String(localized: "\(failing) documents don't pass these rules."))
                    .foregroundStyle(failing == 0 ? Color.secondary : StudioColor.waiting)
            }
            Spacer()
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// A short capsule label: an index's type and properties, a rule's "required".
struct MongoBadge: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}
