import Foundation

/// One model request seen in a local log. Holds no prompt or reply text.
struct Usage {
    let date: Date
    let source: String   // where it ran: "Code", "Desktop", "claude.ai", "ChatGPT", "Gemini", "Search"
    let model: Model
    let output, thinking: Int
    let effort: String?
    let impact: Impact
}

/// Complete lines appended to `path` since the last call; a half-written last line waits for next time.
func newLines(_ path: String, offsets: inout [String: UInt64]) -> [Data] {
    guard let h = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? h.close() }
    let start = offsets[path] ?? 0
    try? h.seek(toOffset: start)
    guard let data = try? h.readToEnd(), let nl = data.lastIndex(of: 0x0A) else { return [] }
    offsets[path] = start + UInt64(nl - data.startIndex + 1)
    return data[...nl].split(separator: 0x0A).map { Data($0) }
}
