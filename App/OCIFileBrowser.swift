import BuiltinTools
import SwiftUI

struct OCIFileBrowser: View {
    let files: [OCIFile]
    @State private var query = ""
    @State private var selection: Int?
    @State private var data: Data?
    @State private var failed = false
    @State private var hex = false
    @State private var page = 0

    var body: some View {
        DisclosureGroup("Image files") {
            TextField("Filter image paths", text: $query)
                .textFieldStyle(.roundedBorder)
            List(selection: $selection) {
                ForEach(files.indices.filter { query.isEmpty || files[$0].path.localizedCaseInsensitiveContains(query) },
                        id: \.self) { index in
                    HStack {
                        Text(verbatim: files[index].path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(verbatim: String(files[index].manifest.prefix(19)))
                            .foregroundStyle(.secondary)
                    }.font(.body.monospaced()).help(files[index].manifest).tag(index)
                }
            }.frame(height: 180)
            if let selection, files.indices.contains(selection) {
                Text(verbatim: files[selection].path).textSelection(.enabled)
                if let data {
                    HStack {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))
                        Spacer()
                        Toggle("Hexadecimal", isOn: $hex).toggleStyle(.button)
                        if hex {
                            Button { page -= 1 } label: { Image(systemName: "chevron.left") }.disabled(page == 0)
                            Text(verbatim: "\(page + 1) / \(max(1, (data.count + 4095) / 4096))")
                            Button { page += 1 } label: { Image(systemName: "chevron.right") }
                                .disabled((page + 1) * 4096 >= data.count)
                        }
                    }
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: hex ? dumpPage(data) : String(decoding: data, as: UTF8.self))
                            .font(.body.monospaced()).textSelection(.enabled)
                    }.frame(maxWidth: .infinity, minHeight: 160, maxHeight: 360, alignment: .topLeading)
                } else if failed {
                    Text("Cannot read this image file. The layer may have changed or the file may exceed 1 MiB.")
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .onChange(of: query) { selection = nil }
        .task(id: selection) {
            data = nil
            failed = false
            page = 0
            guard let selection, files.indices.contains(selection) else { return }
            do {
                let bytes = try await files[selection].read()
                try Task.checkCancellation()
                hex = bytes.contains(0) || String(data: bytes, encoding: .utf8) == nil
                data = bytes
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func dumpPage(_ data: Data) -> String {
        let start = page * 4096
        return stride(from: start, to: min(data.count, start + 4096), by: 16).map { offset in
            let bytes = data[offset..<min(offset + 16, data.count)]
            return String(format: "%08x  ", offset) + bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
        }.joined(separator: "\n")
    }
}
