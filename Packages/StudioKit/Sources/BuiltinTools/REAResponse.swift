import Foundation

extension ArtifactInspection {
    /// Offline display only. Do not retain provider payloads or execute continuation arguments.
    static func reaResponse(_ data: Data) throws -> Self {
        typealias Object = [String: Any]
        let invalid = CocoaError(.fileReadCorruptFile)
        guard data.count <= 8_388_608,
              let envelope = try JSONSerialization.jsonObject(with: data) as? Object else { throw invalid }
        func offset(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let result = Int(number.stringValue), result >= 0 else { return nil }
            return result
        }
        func normalizedRows(_ value: Any, remaining: inout Int) throws -> [String] {
            let bytes = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .prettyPrinted, .sortedKeys])
            guard bytes.count <= remaining else { throw CocoaError(.fileReadTooLarge) }
            remaining -= bytes.count
            return String(decoding: bytes, as: UTF8.self).split(separator: "\n").prefix(5001).map(String.init)
        }
        var remaining = 8_388_608
        // Offline display of revision 2 bundles. Do not retain manifests, raw payloads or session access.
        if envelope["records"] != nil, envelope["evidence_format"] != nil, envelope["evidence_id"] == nil {
            let manifests = ["artifacts", "providers", "environments", "scenarios", "captures", "unknowns"]
            guard offset(envelope["evidence_format"]) == 2,
                  manifests.allSatisfy({ envelope[$0] is [Object] }),
                  let records = envelope["records"] as? [Object] else { throw invalid }
            guard records.count <= 5000 else { throw CocoaError(.fileReadTooLarge) }
            var ids = Set<String>(), inventory = [String](), groups = [Group]()
            var available = 5000, incomplete = false
            for (index, record) in records.enumerated() {
                try Task.checkCancellation()
                guard offset(record["evidence_format"]) == 2,
                      let id = record["evidence_id"] as? String, id.hasPrefix("ev_"), id.utf8.count == 67,
                      id.utf8.dropFirst(3).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      ids.insert(id).inserted, let operation = record["operation"] as? String,
                      !operation.isEmpty, operation.utf8.count <= 1024,
                      let value = record["normalized_result"], record["raw_result"] != nil,
                      record["analysis_profile"] is Object || record["analysis_profile"] is NSNull else { throw invalid }
                inventory.append("[\(index)] " + id.debugDescription + " " + operation.debugDescription)
                let result = value as? Object
                let coverage = result?["coverage"] as? Object
                if result?["parent_evidence_id"] is String || offset(coverage?["next_offset"]) != nil {
                    incomplete = true
                }
                guard available > 0 else { incomplete = true; continue }
                let rows = try normalizedRows(value, remaining: &remaining)
                if rows.count > available { incomplete = true }
                let shown = Array(rows.prefix(available))
                groups.append(Group(key: "records[\(index)].normalized_result", rows: shown))
                available -= shown.count
            }
            groups.insert(Group(key: "records", rows: inventory), at: 0)
            return Self(format: "REA Evidence bundle", groups: groups, incomplete: incomplete)
        }
        func continuation(_ step: Object?) -> [String] {
            guard let arguments = step?["arguments"] as? Object else { return [] }
            var rows = [String]()
            for field in ["evidence_id", "parent_evidence_id", "session_id"] {
                if let value = arguments[field] as? String {
                    rows.append(field + " = " + String(value.prefix(1024)))
                }
            }
            if let source = arguments["source"] as? Object, source["kind"] as? String == "retained-evidence",
               let id = source["evidence_id"] as? String, !id.isEmpty {
                rows.append("source.evidence_id = " + String(id.prefix(1024)))
            }
            if let view = arguments["view"] as? Object {
                if let kind = view["kind"] as? String { rows.append("view = " + String(kind.prefix(128))) }
                if let facet = view["facet"] as? String { rows.append("facet = " + String(facet.prefix(128))) }
                for field in ["offset", "limit"] {
                    if let number = offset(view[field]) { rows.append(field + " = " + String(number)) }
                }
            }
            return rows
        }
        // A saved progress notification reports status only; REA sends no total or percentage.
        if envelope["method"] as? String == "notifications/progress" {
            guard let params = envelope["params"] as? Object, let progress = params["progress"] as? NSNumber,
                  CFGetTypeID(progress) != CFBooleanGetTypeID() else { throw invalid }
            var rows = ["progress = " + progress.stringValue]
            if let message = params["message"] as? String { rows.append("message = " + String(message.prefix(4096))) }
            return Self(format: "REA progress", groups: [Group(key: "progress", rows: rows)], incomplete: true)
        }
        // `rea doctor --json` readiness: provider availability and failed checks only.
        // Host identity, catalog digests and registration environments are not shown.
        if let healthy = envelope["healthy"] as? Bool, let providers = envelope["providerInspections"] as? [Object] {
            var readiness = ["healthy = " + String(healthy)]
            if let environment = envelope["environment_healthy"] as? Bool {
                readiness.append("environment_healthy = " + String(environment))
            }
            let native = envelope["native_analysis"] as? Object
            if let status = native?["status"] as? String { readiness.append("native_analysis = " + String(status.prefix(128))) }
            if let blocking = native?["blocking_checks"] as? [String], !blocking.isEmpty {
                readiness.append("blocking_checks = " + blocking.prefix(100).map { String($0.prefix(128)) }.joined(separator: ", "))
            }
            var rows: [String] = []
            for provider in providers.prefix(5000) {
                guard let id = provider["id"] as? String, let available = provider["available"] as? Bool else { throw invalid }
                var row = String(id.prefix(128)) + " available = " + String(available)
                if let configured = provider["configured"] as? Bool { row += ", configured = " + String(configured) }
                if let version = provider["providerVersion"] as? String { row += ", version = " + String(version.prefix(128)) }
                if let failed = (provider["checks"] as? [Object])?.first(where: { $0["ok"] as? Bool == false }),
                   let code = failed["code"] as? String ?? failed["classification"] as? String {
                    row += ", " + String(code.prefix(128))
                }
                rows.append(row)
            }
            var checks: [String] = []
            for check in (envelope["checks"] as? [Object] ?? []).prefix(5000) where check["ok"] as? Bool == false {
                guard let name = check["name"] as? String else { continue }
                var row = String(name.prefix(128))
                if let kind = check["classification"] as? String { row += " " + String(kind.prefix(128)) }
                if let remediation = check["remediation"] as? String { row += ": " + String(remediation.prefix(256)) }
                checks.append(row)
            }
            var groups = [Group(key: "readiness", rows: readiness), Group(key: "providers", rows: rows)]
            if !checks.isEmpty { groups.append(Group(key: "failed_checks", rows: checks)) }
            return Self(format: "REA doctor", groups: groups, incomplete: false)
        }
        var body = envelope["result"] as? Object ?? envelope
        // CLI `--full-output` wraps a successful result as {ok, data, meta}.
        if envelope["ok"] as? Bool == true, envelope["meta"] is Object, let data = envelope["data"] as? Object {
            body = data
        }
        // CLI `--json` prints a failure flat: a short `error` label beside code and message.
        if body["error"] is String, body["message"] is String, body["code"] != nil {
            var error = body
            error["error"] = nil
            body = ["error": error]
        }
        let failed = body["isError"] as? Bool == true
        // A saved resources/read reply wraps one complete record in a text resource.
        // Match the identifier locally. Never resolve a URI supplied by the report.
        if !failed, body["error"] == nil, body["structuredContent"] == nil,
           body["content"] == nil, body["normalized_result"] == nil, body["contents"] != nil {
            guard let resources = body["contents"] as? [Object], resources.count == 1,
                  let resource = resources.first, resource["blob"] == nil,
                  let uri = resource["uri"] as? String,
                  let text = resource["text"] as? String,
                  let record = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object,
                  let id = record["evidence_id"] as? String,
                  uri.utf8.elementsEqual(("rea://evidence/" + id).utf8),
                  !id.contains(where: { "/?#".contains($0) || $0.isWhitespace }),
                  record["normalized_result"] != nil, record["raw_result"] != nil,
                  record["analysis_profile"] is Object || record["analysis_profile"] is NSNull else { throw invalid }
            body = record
        } else if !failed, let structured = body["structuredContent"] as? Object {
            body = structured
        } else if let content = body["content"] as? [Object],
                  let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String {
            guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object else { throw invalid }
            body = object
        }
        if failed || body["error"] != nil {
            guard let error = body["error"] as? Object, let message = error["message"] as? String else { throw invalid }
            var rows = [String(message.prefix(4096))]
            if let code = error["code"] as? String { rows.insert(String(code.prefix(256)), at: 0) }
            if let code = error["code"] as? Int { rows.insert(String(code), at: 0) }
            // REA's error contract: category separates cancellation from timeout; retryable is its own flag.
            if let category = error["category"] as? String { rows.append("category = " + String(category.prefix(128))) }
            if let retryable = error["retryable"] as? Bool { rows.append("retryable = " + String(retryable)) }
            let details = error["details"] as? Object
            let limits = details?["reported_limits"] as? Object
            let budget = limits?["agent_budget"] as? Object
            let data = error["data"] as? Object
            let next = budget?["next"] as? Object ?? limits?["continuation"] as? Object ?? data?["next"] as? Object
            var recovery = continuation(next)
            if let retry = error["retry_class"] as? String { recovery.append("retry_class = " + String(retry.prefix(128))) }
            if let step = error["recovery"] as? Object, let kind = step["kind"] as? String {
                recovery.append("kind = " + String(kind.prefix(128)))
                if let operation = step["operation"] as? String { recovery.append("operation = " + String(operation.prefix(1024))) }
                if let timeout = offset(step["timeout_ms"]) { recovery.append("timeout_ms = " + String(timeout)) }
            }
            // Only the reference to kept partial work; an inline observation's content is not shown.
            if let partial = details?["partial_observation"] as? Object, let kind = partial["kind"] as? String {
                recovery.append("partial_observation = " + String(kind.prefix(128)))
                if let id = partial["evidence_id"] as? String { recovery.append("partial_observation.evidence_id = " + String(id.prefix(1024))) }
            }
            if let history = details?["cleanup_history"] as? [Any] {
                recovery.append("cleanup_history = " + String(history.count))
            }
            if let remediation = error["remediation"] as? Object, let action = remediation["action"] as? String {
                recovery.append("remediation.action = " + String(action.prefix(256)))
            }
            var groups = [Group(key: "error", rows: rows)]
            if !recovery.isEmpty { groups.append(Group(key: "recovery", rows: recovery)) }
            return Self(format: "REA error", groups: groups, incomplete: true)
        }

        // get_evidence_bundle discovery: summary rows and record selections are not Evidence bundles.
        let selectionKinds = ["evidence-bundle-summary", "evidence-bundle-summary-compact",
                              "evidence-record-selection", "evidence-record-selection-compact"]
        let selection = (body["kind"] as? String).map { _ in body } ?? body["result"] as? Object
        if let selection, let kind = selection["kind"] as? String, selectionKinds.contains(kind) {
            guard var records = selection["records"] as? [Object] else { throw invalid }
            guard records.count <= 5000 else { throw CocoaError(.fileReadTooLarge) }
            if kind.hasSuffix("-compact") {
                // Merge { ...groups[group], ...fields } in order; group indexes start at zero on each page.
                guard let shared = selection["groups"] as? [Object] else { throw invalid }
                records = try records.map { entry in
                    guard let group = offset(entry["group"]), group < shared.count else { throw invalid }
                    var merged = shared[group]
                    for (key, value) in entry where key != "group" { merged[key] = value }
                    return merged
                }
            }
            let summaryRows = kind.hasPrefix("evidence-bundle-summary")
            var counts = [String]()
            for field in ["matching_records", "total_retained_records", "direct_links", "missing_direct_links"] {
                if let number = offset(selection[field]) { counts.append(field + " = " + String(number)) }
            }
            let page = selection["page"] as? Object
            let nextOffset = offset(summaryRows ? page?["next_offset"] : selection["next_offset"])
            if let nextOffset { counts.append("next_offset = " + String(nextOffset)) }
            var inventory = [String](), groups = [Group](), available = 5000, truncated = false
            for (index, record) in records.enumerated() {
                try Task.checkCancellation()
                guard let id = record["evidence_id"] as? String, !id.isEmpty, id.utf8.count <= 1024 else { throw invalid }
                let operation = (record["operation"] as? String).map { " " + String($0.prefix(1024)).debugDescription } ?? ""
                inventory.append("[\(index)] " + id.debugDescription + operation)
                guard !summaryRows, let value = record["normalized_result"] else { continue }
                guard available > 0 else { truncated = true; continue }
                let rows = try normalizedRows(value, remaining: &remaining)
                if rows.count > available { truncated = true }
                let shown = Array(rows.prefix(available))
                groups.append(Group(key: "records[\(index)].normalized_result", rows: shown))
                available -= shown.count
            }
            groups.insert(Group(key: "records", rows: inventory), at: 0)
            if !counts.isEmpty { groups.insert(Group(key: "selection", rows: counts), at: 0) }
            if let missing = selection["missing_evidence_links"] as? [Any], !missing.isEmpty {
                groups.append(Group(key: "missing_evidence_links", rows: missing.prefix(5000).map { String(describing: $0).prefix(1024) }.map(String.init)))
            }
            return Self(format: summaryRows ? "REA bundle summary" : "REA record selection", groups: groups,
                        incomplete: summaryRows || nextOffset != nil || truncated)
        }
        let summary = body["summary"] as? Object
        let record = summary ?? body
        guard let value = record["normalized_result"] else { throw invalid }
        let normalized = value as? Object ?? [:]
        let parent = normalized["parent_evidence_id"] as? String
        let partial = summary != nil || parent != nil
        // A saved response cannot recover the historical session cache by reconnecting.
        // Display its normalized data without treating it as complete Evidence.
        let reference = record["session_metadata_ref"]
        let missingMetadata = !partial && record["analysis_profile"] == nil &&
            (reference is Object || (reference as? String)?.isEmpty == false)
        guard let id = (record["evidence_id"] as? String) ?? parent, !id.isEmpty, id.utf8.count <= 1024,
              partial || (record["raw_result"] != nil &&
                  (missingMetadata || record["analysis_profile"] is Object || record["analysis_profile"] is NSNull)) else { throw invalid }
        var identity = ["evidence_id = " + id]
        if let parent { identity.append("parent_evidence_id = " + String(parent.prefix(1024))) }
        let delivery = body["delivery"] as? Object
        var next = continuation(delivery?["next"] as? Object)
        let coverage = normalized["coverage"] as? Object
        let nextOffset = offset(coverage?["next_offset"])
        if let nextOffset {
            next.append("next_offset = " + String(nextOffset))
        }
        let lines = try normalizedRows(value, remaining: &remaining)
        var groups = [Group(key: "evidence", rows: identity),
                      Group(key: "normalized_result", rows: Array(lines.prefix(5000)))]
        if missingMetadata {
            groups.append(Group(key: "recovery", rows: ["session_metadata_ref = unresolved", "evidence_id = " + id]))
        }
        if !next.isEmpty { groups.append(Group(key: "continuation", rows: next)) }
        let format = missingMetadata ? "REA metadata reference" : (partial ? "REA summary" : "REA Evidence")
        return Self(format: format, groups: groups, incomplete: partial || missingMetadata || nextOffset != nil || lines.count > 5000)
    }
}
