import Foundation
import SQLite3

// Google Antigravity, the desktop app and the `agy` CLI. Each conversation is a SQLite file in
// ~/.gemini/antigravity{,-cli}/conversations whose rows hold protobuf blobs. The format is the app's own
// and undocumented, so everything here fails quietly. Field numbers were read off real files (Dec 2026):
//   steps.metadata:      1 { 1: created, seconds }, 9 { 2: input, 3: output (with thinking), 9: thinking }, 12: generation id
//   gen_metadata.data:   4: generation id, 1 { 19: model id, 21: display name such as "Gemini 4 Hydrogen (Low)" }
// Only counts and model names are read. No text is kept.

private let antigravityDirs = [("~/.gemini/antigravity/conversations", "Antigravity"),
                               ("~/.gemini/antigravity-cli/conversations", "Antigravity CLI")]

/// Protobuf wire format, just enough to walk it: each field's number, and its varint value or byte range in `b`.
func protoFields(_ b: [UInt8], _ r: Range<Int>) -> [(num: Int, value: Int, range: Range<Int>)] {
    var out: [(Int, Int, Range<Int>)] = [], i = r.lowerBound
    while i < r.upperBound {
        guard let key = varint(b, &i) else { return out }
        switch key & 7 {
        case 0: guard let v = varint(b, &i) else { return out }; out.append((key >> 3, v, i..<i))
        case 1: i += 8
        case 5: i += 4
        case 2:
            guard let n = varint(b, &i), n >= 0, i + n <= r.upperBound else { return out }
            out.append((key >> 3, n, i..<(i + n))); i += n
        default: return out
        }
    }
    return out
}

/// The first field along `path`, e.g. [9, 3] for field 3 inside field 9.
func protoField(_ b: [UInt8], _ path: Int...) -> (value: Int, range: Range<Int>)? {
    var r = b.indices, found: (value: Int, range: Range<Int>)?
    for n in path {
        guard let f = protoFields(b, r).first(where: { $0.num == n }) else { return nil }
        found = (f.value, f.range); r = f.range
    }
    return found
}

func protoString(_ b: [UInt8], _ path: Int...) -> String? {
    var r = b.indices
    for n in path { guard let f = protoFields(b, r).first(where: { $0.num == n }) else { return nil }; r = f.range }
    return String(bytes: b[r], encoding: .utf8)
}

/// EcoLogits' model for an Antigravity model id and display name, and the effort in the name's parentheses.
func antigravityModel(id: String, display: String, catalog: Catalog) -> (Model, effort: String?) {
    let paren = display.range(of: #"\s*\(([^)]*)\)\s*$"#, options: .regularExpression)
    let base = paren.map { String(display[..<$0.lowerBound]) } ?? display
    let effort = paren.map { display[$0].trimmingCharacters(in: CharacterSet(charactersIn: " ()")).lowercased() }
        .flatMap { ["low", "medium", "high", "xhigh", "max"].contains($0) ? $0 : nil }
    let slug = base.lowercased().replacingOccurrences(of: " ", with: "-")   // "Claude Opus 4.6" → "claude-opus-4.6"
    let dashed = slug.replacingOccurrences(of: ".", with: "-")
    for name in [id, slug, dashed, slug + "-preview"] {
        if let m = catalog[name], EcoLogits.providers[m.provider] != nil { return (m, effort) }
    }
    // Not in EcoLogits (Antigravity's newest Gemini): Google's data centers, an unknown size.
    // ponytail: the same wide size range as unknown browser models; narrow it once EcoLogits lists the model.
    return (Model(name: base.isEmpty ? id : base, provider: id.hasPrefix("gemini") ? "google_genai" : "other",
                  total: 200...1000, active: 20...100, tps: nil, ttft: nil), effort)
}

/// Reads Antigravity conversations. Re-reads a file only when it (or its WAL) changed.
final class AntigravityReader {
    private var stamps: [String: Date] = [:]
    private var genIdx: [String: Int64] = [:]                       // last gen_metadata row read, per file
    private var models: [String: (id: String, display: String)] = [:]   // by generation id
    private var seen = Set<String>()                                // generation ids already counted

    func read(since cutoff: Date, catalog: Catalog) -> [Usage] {
        let fm = FileManager.default
        var out: [Usage] = []
        for (dir, source) in antigravityDirs {
            let dir = NSString(string: dir).expandingTildeInPath
            for file in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".db") {
                let path = dir + "/" + file
                let mtime = [path, path + "-wal"].compactMap { (try? fm.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }.max()
                guard let mtime, mtime > cutoff, stamps[path] != mtime else { continue }
                stamps[path] = mtime
                out += read(path, source: source, cutoff: cutoff, catalog: catalog)
            }
        }
        return out
    }

    private func read(_ path: String, source: String, cutoff: Date, catalog: Catalog) -> [Usage] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // A WAL database opened read-only needs its -shm, which Antigravity removes when it closes the
        // conversation. With no -wal left, everything is in the main file: open it as immutable instead.
        let closed = !FileManager.default.fileExists(atPath: path + "-wal")
        let url = closed ? "file:" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path) + "?immutable=1" : path
        guard sqlite3_open_v2(url, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(db, 500)
        rows(db, "select idx, data from gen_metadata where idx > \(genIdx[path] ?? -1) order by idx") { idx, b in
            genIdx[path] = idx
            if let id = protoString(b, 4), let model = protoString(b, 1, 19) { models[id] = (model, protoString(b, 1, 21) ?? model) }
        }
        var out: [Usage] = []
        rows(db, "select idx, metadata from steps where metadata is not null") { _, b in
            guard let gen = protoString(b, 12), !seen.contains(gen), let m = models[gen],
                  let secs = protoField(b, 1, 1)?.value, case let date = Date(timeIntervalSince1970: TimeInterval(secs)), date > cutoff,
                  let output = protoField(b, 9, 3)?.value, output > 0 else { return }
            seen.insert(gen)   // a generation that calls tools spans several steps, each carrying its usage
            let (model, effort) = antigravityModel(id: m.id, display: m.display, catalog: catalog)
            out.append(Usage(date: date, source: source, model: model, output: output, thinking: protoField(b, 9, 9)?.value ?? 0,
                             effort: effort, impact: EcoLogits.impact(model, outputTokens: output)))
        }
        return out
    }

    private func rows(_ db: OpaquePointer?, _ sql: String, _ each: (Int64, [UInt8]) -> Void) {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        while sqlite3_step(st) == SQLITE_ROW {
            guard let p = sqlite3_column_blob(st, 1) else { continue }
            each(sqlite3_column_int64(st, 0), Array(UnsafeRawBufferPointer(start: p, count: Int(sqlite3_column_bytes(st, 1)))))
        }
    }
}

func antigravitySelfTest(catalog: Catalog) {
    func v(_ n: Int) -> [UInt8] { var n = n, o: [UInt8] = []; repeat { o.append(UInt8(n & 0x7f) | (n > 0x7f ? 0x80 : 0)); n >>= 7 } while n > 0; return o }
    func int(_ f: Int, _ n: Int) -> [UInt8] { v(f << 3) + v(n) }
    func len(_ f: Int, _ b: [UInt8]) -> [UInt8] { v(f << 3 | 2) + v(b.count) + b }
    // A step as Antigravity writes it: created Dec 1 2026, 22,592 in, 159 out of which 146 thinking.
    let step = len(1, int(1, 1796123964) + int(2, 441731000)) + int(3, 2) + len(9, int(1, 1527) + int(2, 22592) + int(3, 159)
        + int(9, 146) + int(10, 13)) + len(12, Array("gen-1".utf8))
    precondition(protoField(step, 9, 3)?.value == 159 && protoField(step, 9, 9)?.value == 146 && protoField(step, 1, 1)?.value == 1796123964)
    precondition(protoString(step, 12) == "gen-1" && protoField(step, 9, 7) == nil)

    let (hydrogen, effort) = antigravityModel(id: "gemini-4-hydrogen", display: "Gemini 4 Hydrogen (Low)", catalog: catalog)
    precondition(hydrogen.name == "Gemini 4 Hydrogen" && hydrogen.provider == "google_genai" && effort == "low", "unknown Gemini: \(hydrogen)")
    precondition(antigravityModel(id: "gemini-3.5-flash-lite", display: "", catalog: catalog).0.name == "gemini-3.5-flash-lite")
    let opus = antigravityModel(id: "MODEL_PLACEHOLDER_M26", display: "Claude Opus 4.5 (Thinking)", catalog: catalog)
    precondition(opus.0.provider == "anthropic" && opus.effort == nil, "Claude by display name: \(opus)")
    print("antigravity selftest ok")
}
