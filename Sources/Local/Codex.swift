import Foundation

/// The ChatGPT desktop app (built on Codex) and the Codex CLI. Both write each thread to
/// ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl, with one `token_usage_record` line per model response:
/// exact model and token counts. The effort comes from the turn's `turn_context` line before it. No text is kept.
final class CodexReader {
    private let dir = NSString(string: "~/.codex/sessions").expandingTildeInPath
    private var offsets: [String: UInt64] = [:]
    private var sources: [String: String] = [:], efforts: [String: String] = [:]   // per file
    private var seen = Set<String>()
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    func read(since cutoff: Date, catalog: Catalog) -> [Usage] {
        let fm = FileManager.default
        var out: [Usage] = []
        for file in fm.enumerator(atPath: dir)?.allObjects as? [String] ?? [] where file.hasSuffix(".jsonl") {
            let path = dir + "/" + file
            guard let mtime = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, mtime > cutoff else { continue }
            for line in newLines(path, offsets: &offsets) {
                if let u = parse(line, path: path, cutoff: cutoff, catalog: catalog) { out.append(u) }
            }
        }
        return out
    }

    func parse(_ line: Data, path: String, cutoff: Date, catalog: Catalog) -> Usage? {
        guard let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let p = d["payload"] as? [String: Any] else { return nil }
        switch d["type"] as? String {
        case "session_meta":
            sources[path] = p["originator"] as? String == "Codex Desktop" ? "ChatGPT" : "Codex"
            return nil
        case "turn_context":
            efforts[path] = p["effort"] as? String
            return nil
        case "token_usage_record":
            guard let id = p["response_id"] as? String, !seen.contains(id),
                  let ts = d["timestamp"] as? String, let date = iso.date(from: ts), date > cutoff,
                  let name = p["model"] as? String, let model = catalog[name],
                  let usage = p["usage"] as? [String: Any], let output = usage["output_tokens"] as? Int
            else { return nil }
            seen.insert(id)
            return Usage(date: date, source: sources[path] ?? "Codex", model: model, output: output,
                         thinking: usage["reasoning_output_tokens"] as? Int ?? 0, effort: efforts[path],
                         impact: EcoLogits.impact(model, outputTokens: output))
        default:
            return nil
        }
    }
}

func codexSelfTest(catalog: Catalog) {
    let r = CodexReader(), cutoff = Date(timeIntervalSince1970: 0)
    func line(_ s: String) -> Usage? { r.parse(Data(s.utf8), path: "t", cutoff: cutoff, catalog: catalog) }
    let record = #"{"timestamp":"2026-12-06T18:30:30.365Z","type":"token_usage_record","payload":{"response_id":"resp_1","model":"gpt-6-luna","usage":{"input_tokens":20045,"output_tokens":13,"reasoning_output_tokens":4}}}"#
    precondition(line(#"{"type":"session_meta","payload":{"originator":"Codex Desktop"}}"#) == nil, "meta")
    precondition(line(#"{"type":"turn_context","payload":{"model":"gpt-6-luna","effort":"medium"}}"#) == nil, "context")
    guard let u = line(record) else { preconditionFailure("token_usage_record not read") }
    precondition(u.source == "ChatGPT" && u.model.name == "gpt-6-luna" && u.output == 13 && u.thinking == 4
                 && u.effort == "medium", "codex usage: \(u)")
    precondition(line(record) == nil, "the same response counts once")
    print("codex selftest ok")
}
