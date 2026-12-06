import Foundation

/// Reads Claude Code transcripts (~/.claude/projects/**/*.jsonl, written by the CLI and the
/// desktop app's Code tab). Incremental: remembers how far into each file it has read.
final class ClaudeCodeReader {
    private let dir = NSString(string: "~/.claude/projects").expandingTildeInPath
    private var offsets: [String: UInt64] = [:]
    private var seen = Set<String>()   // a reply can be logged on several lines with the same message id
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    func read(since cutoff: Date, catalog: Catalog) -> [Usage] {
        let fm = FileManager.default
        var out: [Usage] = []
        // Sessions sit in <project>/*.jsonl, their subagents in <project>/<session>/subagents/**.
        for project in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
            let pdir = (dir as NSString).appendingPathComponent(project)
            for file in fm.enumerator(atPath: pdir)?.compactMap({ $0 as? String }) ?? [] where file.hasSuffix(".jsonl") {
                let path = (pdir as NSString).appendingPathComponent(file)
                guard let mtime = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, mtime > cutoff
                else { continue }
                for line in newLines(path, offsets: &offsets) {
                    if let u = parse(line, cutoff: cutoff, catalog: catalog) { out.append(u) }
                }
            }
        }
        return out
    }

    private func parse(_ line: Data, cutoff: Date, catalog: Catalog) -> Usage? {
        guard line.range(of: Data("\"usage\"".utf8)) != nil,
              let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              d["type"] as? String == "assistant",
              let msg = d["message"] as? [String: Any], let usage = msg["usage"] as? [String: Any],
              let id = msg["id"] as? String, !seen.contains(id),
              let ts = d["timestamp"] as? String, let date = iso.date(from: ts), date > cutoff,
              let name = msg["model"] as? String, let model = catalog[name],
              let output = usage["output_tokens"] as? Int
        else { return nil }
        seen.insert(id)
        let thinking = (usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"] as? Int ?? 0
        return Usage(date: date, source: "Code", model: model, output: output, thinking: thinking,
                     effort: d["perTurnEffort"] as? String, impact: EcoLogits.impact(model, outputTokens: output))
    }
}
