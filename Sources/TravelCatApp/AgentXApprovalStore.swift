import Foundation
import CryptoKit
import Darwin
import AgentXAppSDK
import TravelStorage

/// Canonical v1: strict string-only object; sorted JSON keys, UTF-8, unescaped slash.
/// Paths use NFC, reject aliases rather than silently collapsing them. Text bytes are unchanged.
struct AgentXToolArguments: Codable, Equatable {
    let tool: String
    let path: String
    let text: String?
    var bytes: Int { text?.utf8.count ?? 0 }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    var contentDigest: String? { text.map { Self.digest(Data($0.utf8)) } }
    var canonical: Data {
        var fields = ["path": path]
        if let text { fields["text"] = text }
        return try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    var hash: String { Self.digest(Data(("agentx-tool-v1\n" + tool + "\n").utf8) + canonical) }
    init(tool: String, data: Data) throws {
        try StrictJSONPreflight.validate(data)
        guard data.count <= 131_072, ["read_file", "write_file"].contains(tool),
              let members = try StrictJSONPreflight.objectMembers(data),
              Set(members.keys) == (tool == "read_file" ? Set(["path"]) : Set(["path", "text"])),
              let fields = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let path = fields["path"], Array(path.utf8) == Array(path.precomposedStringWithCanonicalMapping.utf8),
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }),
              path.split(separator: "/").first.map({ ["state", "artifacts", "payload"].contains(String($0)) }) == true,
              fields["text"].map({ $0.utf8.count <= 65_536 }) ?? true else { throw AgentXError.corrupt }
        try AgentXPackageFiles.validatePath(path)
        self.tool = tool; self.path = path; text = fields["text"]
    }
}

/// All callers live on the root-lease owner's main actor. Each mutation reloads disk so
/// Controller and desktop instances share one authoritative ledger, never stale caches.
@MainActor
final class AgentXApprovalStore {
    enum State: String, Codable { case pending, approved, denied, expired, consumed }
    struct Record: Codable {
        let id: String
        let appID: String
        let runID: String
        let tool: String
        let hash: String
        let path: String
        let bytes: Int
        let digest: String?
        let created: Date
        let expires: Date
        var state: State
        var preview: String?
        var outcome: String?
    }
    struct Event: Codable {
        let sequence: Int
        let id: String
        let appID: String
        let runID: String
        let kind: String
        let tool: String
        let outcome: String?
        let hash: String
        let timestamp: Date
    }
    private struct Journal: Codable { var version = 1; let appID: String; let events: [Event] }
    private struct Ledger: Codable { var version = 1; var records: [Record] = []; var events: [Event] = [] }
    private let root: URL
    private let now: () -> Date
    private let persist: (Data, URL) throws -> Void
    private var poisoned = false
    init(root: URL, now: @escaping () -> Date = { Date() }, persist: @escaping (Data, URL) throws -> Void = { try AtomicFileWriter().write($0, to: $1) }) { self.root = root; self.now = now; self.persist = persist }
    private func location() throws -> URL {
        _ = try AppFileAccess(root: root, appID: "approvals", grants: [])
        return try AgentXPackageFiles.safeURL("manager/tool-approvals-v1.json", root: root)
    }
    private func journalApplications() throws -> Set<String> {
        let apps = try AgentXPackageFiles.safeURL("apps", root: root)
        guard FileManager.default.fileExists(atPath: apps.path) else { return [] }
        var found = Set<String>()
        for app in try FileManager.default.contentsOfDirectory(atPath: apps.path) {
            guard (try? AgentXPackageFiles.validateID(app)) != nil else { continue }
            let path = try journalURL(app).path
            var info = stat()
            if lstat(path, &info) == 0 { found.insert(app) }
            else if errno != ENOENT { throw AgentXError.unsafePath }
        }
        return found
    }
    private func load() throws -> Ledger {
        guard !poisoned else { throw AgentXError.unavailable }
        let file = try location()
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw AgentXError.unsafePath }
            guard try journalApplications().isEmpty else { throw AgentXError.unavailable }
            return Ledger()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_size <= 16_777_216 else { throw AgentXError.unsafePath }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        _ = try StrictJSONPreflight.objectMembers(data)
        let ledger = try JSONDecoder().decode(Ledger.self, from: data)
        guard ledger.version == 1, ledger.records.count <= 4096, ledger.events.count <= 32768,
              Set(ledger.records.map(\.id)).count == ledger.records.count else { throw AgentXError.corrupt }
        let expectedApplications = Set(ledger.records.map(\.appID))
        // Reject orphan projections even after an empty bootstrap or a first transaction
        // for a new application; otherwise a fresh instance could overwrite evidence.
        guard try journalApplications() == expectedApplications else { throw AgentXError.unavailable }
        for appID in expectedApplications {
            let expected = try journalBytes(ledger, appID: appID)
            let url = try journalURL(appID)
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard descriptor >= 0 else { throw AgentXError.unavailable }
            defer { close(descriptor) }
            var journalInfo = stat()
            guard fstat(descriptor, &journalInfo) == 0, journalInfo.st_mode & S_IFMT == S_IFREG, journalInfo.st_nlink == 1,
                  journalInfo.st_uid == getuid(), journalInfo.st_mode & 0o077 == 0, journalInfo.st_size <= 16_777_216,
                  try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd() == expected else { throw AgentXError.unavailable }
        }
        return ledger
    }
    private func journalURL(_ appID: String) throws -> URL {
        try AgentXPackageFiles.validateID(appID)
        return try AgentXPackageFiles.safeURL("apps/\(appID)/events/tool-events-v1.json", root: root)
    }
    private func journalBytes(_ ledger: Ledger, appID: String) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Journal(appID: appID, events: ledger.events.filter { $0.appID == appID }))
    }
    private func save(_ ledger: Ledger) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(ledger)
        guard data.count <= 16_777_216, ledger.events.count <= 32768, ledger.records.count <= 4096 else { throw AgentXError.unavailable }
        do {
            let file = try location()
            // Bootstrap first so an interrupted first projection cannot masquerade as a new store.
            if !FileManager.default.fileExists(atPath: file.path) { try persist(encoder.encode(Ledger()), file) }
            // App-first: a failed canonical commit leaves an explicit mismatch. Every
            // store instance checks it before approving or consuming; no repair/replay.
            for appID in Set(ledger.records.map(\.appID)).sorted() { try persist(journalBytes(ledger, appID: appID), journalURL(appID)) }
            try persist(data, file)
        } catch { poisoned = true; throw error }
    }
    private func event(_ kind: String, record: Record, ledger: inout Ledger) {
        ledger.events.append(Event(sequence: ledger.events.count + 1, id: record.id, appID: record.appID,
            runID: record.runID, kind: kind, tool: record.tool, outcome: record.outcome, hash: record.hash, timestamp: now()))
    }
    private func expire(_ ledger: inout Ledger) throws {
        var changed = false
        for index in ledger.records.indices where [.pending, .approved].contains(ledger.records[index].state) && ledger.records[index].expires <= now() {
            ledger.records[index].state = .expired; ledger.records[index].preview = nil
            event("approval.expired", record: ledger.records[index], ledger: &ledger); changed = true
        }
        if changed { try save(ledger) }
    }
    func request(appID: String, runID: String, arguments: AgentXToolArguments, lifetime: TimeInterval = 120) throws -> Record {
        try AgentXPackageFiles.validateID(appID); try AgentXPackageFiles.validateID(runID)
        guard lifetime > 0, lifetime <= 300 else { throw AgentXError.unavailable }
        var ledger = try load(); try expire(&ledger)
        guard ledger.records.count < 4096, ledger.events.count < 32750 else { throw AgentXError.unavailable }
        let record = Record(id: UUID().uuidString.lowercased(), appID: appID, runID: runID, tool: arguments.tool,
            hash: arguments.hash, path: arguments.path, bytes: arguments.bytes, digest: arguments.contentDigest,
            created: now(), expires: now().addingTimeInterval(lifetime), state: .pending, preview: arguments.text)
        ledger.records.append(record)
        event("tool.requested", record: record, ledger: &ledger)
        try save(ledger)
        return record
    }
    func snapshot(appID: String) throws -> [Record] {
        try AgentXPackageFiles.validateID(appID)
        return try load().records.filter { $0.appID == appID }
    }
    func list(appID: String) throws -> [Record] {
        try AgentXPackageFiles.validateID(appID)
        var ledger = try load(); try expire(&ledger)
        return ledger.records.filter { $0.appID == appID }
    }
    func decide(id: String, appID: String, hash: String, approve: Bool) throws {
        var ledger = try load(); try expire(&ledger)
        guard let index = ledger.records.firstIndex(where: { $0.id == id && $0.appID == appID && $0.hash == hash }),
              ledger.records[index].state == .pending else { throw AgentXError.unavailable }
        ledger.records[index].state = approve ? .approved : .denied
        if !approve { ledger.records[index].preview = nil }
        event(approve ? "approval.approved" : "approval.denied", record: ledger.records[index], ledger: &ledger)
        try save(ledger)
    }
    func consume(id: String, appID: String, runID: String, hash: String) throws {
        var ledger = try load(); try expire(&ledger)
        guard let index = ledger.records.firstIndex(where: { $0.id == id && $0.appID == appID && $0.runID == runID && $0.hash == hash }),
              ledger.records[index].state == .approved else { throw AgentXError.unavailable }
        ledger.records[index].state = .consumed; ledger.records[index].preview = nil
        ledger.records[index].outcome = "uncertain_reconciliation_required"
        event("approval.consumed", record: ledger.records[index], ledger: &ledger)
        try save(ledger)
    }
    func record(id: String, appID: String, kind: String, outcome: String? = nil) throws {
        var ledger = try load()
        guard let index = ledger.records.firstIndex(where: { $0.id == id && $0.appID == appID }) else { throw AgentXError.unavailable }
        if let outcome { ledger.records[index].outcome = outcome }
        event(kind, record: ledger.records[index], ledger: &ledger)
        try save(ledger)
    }
    func recover() throws {
        var ledger = try load(); var changed = false
        for index in ledger.records.indices where [.pending, .approved].contains(ledger.records[index].state) {
            ledger.records[index].state = .expired; ledger.records[index].preview = nil
            event("approval.interrupted", record: ledger.records[index], ledger: &ledger); changed = true
        }
        if changed { try save(ledger) }
    }
    func invalidate(appID: String, runID: String? = nil) throws {
        var ledger = try load(); var changed = false
        for index in ledger.records.indices where ledger.records[index].appID == appID && (runID == nil || ledger.records[index].runID == runID) && [.pending, .approved].contains(ledger.records[index].state) {
            ledger.records[index].state = .expired; ledger.records[index].preview = nil
            event("approval.invalidated", record: ledger.records[index], ledger: &ledger); changed = true
        }
        if changed { try save(ledger) }
    }
    func events(appID: String) throws -> [Event] { try load().events.filter { $0.appID == appID } }
}
