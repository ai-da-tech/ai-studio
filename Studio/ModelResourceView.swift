import LocalInference
import SwiftUI

struct ModelResourceView: View {
    let model: String
    let adapter: String?
    @Binding var context: Int
    @State private var resources: ModelResources?
    @State private var loading = true

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .memory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let resources {
                let length = context == 0 ? EngineSettings.llamaDefaultContext : context
                LabeledContent("Local weights and adapter") { Text(verbatim: bytes(resources.weights)) }
                LabeledContent("Physical memory") { Text(verbatim: bytes(resources.physicalMemory)) }
                if let disk = resources.freeDisk {
                    LabeledContent("Available disk space") { Text(verbatim: bytes(disk)) }
                }
                if let cache = resources.cache(length) {
                    LabeledContent("Estimated context cache") { Text(verbatim: "≈ " + bytes(cache)) }
                    if let suggested = resources.suggestedContext {
                        if length > suggested {
                            Text("The selected context exceeds the suggested limit.").foregroundStyle(.orange)
                        }
                        if length != suggested {
                            Button("Use suggested context (\(suggested) tokens)") { context = suggested }
                        }
                    } else if resources.trainedContext != nil {
                        Text("No listed context fits the estimated memory budget.").foregroundStyle(.orange)
                    }
                    Text("Estimate for an F16 cache. The suggestion reserves 25% of RAM for other work. Actual memory use varies.")
                } else {
                    Text("The model does not provide enough information to estimate the cache.")
                }
            } else if loading {
                ProgressView().controlSize(.small)
            } else {
                Text("Choose a downloaded GGUF to estimate resources.")
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .task(id: [model, adapter ?? ""]) {
            resources = nil
            loading = true
            let estimate = try? await ModelResources.inspect(model: model, adapter: adapter)
            guard !Task.isCancelled else { return }
            resources = estimate
            loading = false
        }
    }
}
