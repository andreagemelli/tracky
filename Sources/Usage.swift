import Foundation

/// One model request seen in a local log. Holds no prompt or reply text.
struct Usage {
    let date: Date
    let source: String
    let model: Model
    let output, thinking: Int
    let effort: String?
    let impact: Impact
}

/// Complete lines appended to `path` since the last call; a half-written last line waits for next time.
func newLines(_ path: String, offsets: inout [String: UInt64]) -> [Data] {
    guard let h = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? h.close() }
    var start = offsets[path] ?? 0
    if let size = try? h.seekToEnd(), size < start { start = 0 }   // truncated or replaced: read it again from the top
    try? h.seek(toOffset: start)
    guard let data = try? h.readToEnd(), let nl = data.lastIndex(of: 0x0A) else { return [] }
    offsets[path] = start + UInt64(nl - data.startIndex + 1)
    return data[...nl].split(separator: 0x0A).map { Data($0) }
}

/// Appends one JSON line in a single write on an O_APPEND descriptor, so concurrent writers (one native host per
/// browser reply) never interleave or overwrite each other. The file is readable by its owner only.
@discardableResult
func appendLine(_ obj: [String: Any], to path: String) -> Bool {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
    let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    let line = data + Data([0x0A])
    return line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) } == line.count
}

/// Drops lines older than a day, the most Tracky ever shows, so the logs Tracky writes stay small. Run at launch.
func pruneLog(_ path: String, keepingAfter cutoff: Date = Date().addingTimeInterval(-24 * 3600)) {
    guard let data = FileManager.default.contents(atPath: path) else { return }
    let iso = ISO8601DateFormatter()
    let lines = data.split(separator: 0x0A)
    let kept = lines.filter { line in
        guard let d = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              let date = (d["ts"] as? String).flatMap(iso.date(from:)) else { return false }
        return date > cutoff
    }
    guard kept.count < lines.count else { return }
    let out = kept.reduce(into: Data()) { $0 += $1; $0.append(0x0A) }
    try? out.write(to: URL(fileURLWithPath: path), options: .atomic)
    chmod(path, 0o600)
}
