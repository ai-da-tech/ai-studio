import LocalInference
import StudioArt
import SwiftUI

/// All that is known of a model, as rows of a form: what it is (architecture, parameters, experts), how its weights
/// are stored (format, precision, quantized for MLX and the like) and whether the engine here loads them, the context
/// it was trained for, its sizes, and what it needs of memory — its weights at each quantization, and the cache a
/// context fills.
struct ModelSpecView: View {
    let spec: ModelSpec
    /// The weights' formats, from the repository's or the folder's file names.
    var formats: [String] = []
    /// Bytes on disk, for a model on this Mac.
    var disk: Int64?
    var license: String?
    @AppStorage(LocalEngineOptions.quantizationKey) private var quantization = "4"
    @AppStorage(LocalEngineOptions.contextKey) private var contextLength = 0

    var body: some View {
        if spec.architecture != nil || spec.modelType != nil {
            LabeledContent("Architecture") {
                Text(verbatim: [spec.modelType, spec.architecture].compactMap(\.self).joined(separator: " · "))
                    .textSelection(.enabled)
            }
        }
        if let parameters = spec.parameterCount {
            LabeledContent("Parameters") {
                Text(verbatim: parametersText(parameters))
            }
        }
        LabeledContent("Weights") {
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: (formats + [spec.precision].compactMap(\.self)).joined(separator: " · ").nonEmpty ?? "—")
                if let disk {
                    Text("\(ByteCountFormatter.string(fromByteCount: disk, countStyle: .file)) on disk")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        LabeledContent("Engine") {
            if !formats.isEmpty && !formats.contains("safetensors") {
                Text("Doesn't load it: it loads safetensors only").foregroundStyle(StudioColor.failure)
            } else if let quantized = spec.quantization {
                Text("Doesn't load it: already quantized (\(quantized.method.uppercased())), it loads 16-bit weights and quantizes them itself")
                    .foregroundStyle(StudioColor.waiting)
                    .multilineTextAlignment(.trailing)
            } else if quantization.isEmpty {
                Text("Loads its weights as they are")
            } else {
                Text("Quantizes it to \(quantization) bits as it loads it")
            }
        }
        if let context = spec.context {
            LabeledContent("Context") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(tokens(context)) tokens")
                    if let rope = spec.ropeScaling {
                        Text("up to \(tokens(Int(Double(context) * rope.factor))) with \(rope.kind) ×\(rope.factor.formatted())")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let window = spec.slidingWindow {
                        Text("sliding window of \(tokens(window))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if let layers = spec.layers {
            LabeledContent("Layers") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: "\(layers)" + (spec.hiddenSize.map { " × \($0)" } ?? ""))
                    if let heads = spec.heads {
                        Text(headsText(heads)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if let vocabulary = spec.vocabulary {
            LabeledContent("Vocabulary") {
                Text("\(vocabulary.formatted()) tokens")
            }
        }
        if let parameters = spec.parameterCount {
            LabeledContent("Memory for the weights") {
                HStack(spacing: 10) {
                    ForEach(["4", "6", "8", ""], id: \.self) { bits in
                        let bytes = MemoryEstimate.weightBytes(parameters: parameters, quantization: bits.isEmpty ? nil : bits)
                        Text(verbatim: "\(bits.isEmpty ? "16" : bits)-bit \(memory(bytes))")
                            .fontWeight(bits == quantization ? .semibold : .regular)
                            .foregroundStyle(bits == quantization ? .primary : .secondary)
                    }
                }
                .monospacedDigit()
            }
        }
        if let max = spec.context, spec.cacheBytes(tokens: 1) != nil {
            LabeledContent("Memory for the context") {
                HStack(spacing: 10) {
                    ForEach(cacheLengths(max), id: \.self) { length in
                        Text(verbatim: "\(tokens(length)) \(memory(spec.cacheBytes(tokens: length) ?? 0))")
                            .fontWeight(length == contextLength ? .semibold : .regular)
                            .foregroundStyle(length == contextLength ? .primary : .secondary)
                    }
                }
                .monospacedDigit()
            }
            .help("The cache of keys and values, 16-bit, for that many tokens of conversation")
        }
        if spec.parameterTypes.count > 1 || (spec.parameterTypes.count == 1 && spec.quantization != nil) {
            LabeledContent("Tensor types") {
                Text(verbatim: spec.parameterTypes.sorted { $0.value > $1.value }
                    .map { "\($0.key) \(count($0.value))" }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
            }
        }
        if let license {
            LabeledContent("License") { Text(verbatim: license) }
        }
    }

    private func parametersText(_ parameters: Int64) -> String {
        var text = count(parameters)
        if spec.parameters == nil || spec.quantization != nil { text = "≈ " + text }
        if let experts = spec.experts, experts > 1, let perToken = spec.expertsPerToken {
            let active = spec.activeParameterCount.map { String(localized: "\(count($0)) active, ") } ?? ""
            text += " · " + active + String(localized: "\(perToken) of \(experts) experts a token")
        }
        return text
    }

    private func headsText(_ heads: Int) -> String {
        var text = String(localized: "\(heads) attention heads")
        if let shared = spec.keyValueHeads, shared < heads { text += " · " + String(localized: "\(shared) for keys and values") }
        if let head = spec.headDimension { text += " · " + String(localized: "\(head) each") }
        return text
    }

    /// 4K, 32K, the engine's setting and the model's most, in order.
    private func cacheLengths(_ max: Int) -> [Int] {
        Set([4096, 32768, contextLength, max].filter { $0 > 0 && $0 <= max }).sorted()
    }

    private func count(_ value: Int64) -> String {
        let number = Double(value)
        if number >= 1e9 { return (number / 1e9).formatted(.number.precision(.significantDigits(3))) + "B" }
        if number >= 1e6 { return (number / 1e6).formatted(.number.precision(.significantDigits(3))) + "M" }
        return value.formatted()
    }

    private func tokens(_ value: Int) -> String {
        value >= 1024 && value % 1024 == 0 ? "\(value / 1024)K" : value.formatted()
    }

    private func memory(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
