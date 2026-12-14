// CampusStream local Wi-Fi synchronization.
//
// This is a second transport for the existing USB sync spool
// (CampusStreamUSB/outbox and CampusStreamUSB/inbox). It moves the same
// immutable, individually verified envelopes with the same newest-wins rules
// as macOS/USBHelper/campus_usb.py. Importing them is still done by the
// existing usbTick() code, so both transports can be used at the same time.
//
// Devices find each other with Bonjour (_campusstream._tcp) on the local
// network or Apple peer-to-peer Wi-Fi, and only talk to devices that know
// the same pairing code. The code is never sent: it is turned into a TLS
// pre-shared key, so a device without it cannot complete the handshake.
//
// The file is identical in the iOS and macOS targets.

import Foundation
import Network
import CryptoKit
import Security
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Envelope names (same rules as `key` in campus_usb.py)

struct CampusSyncRevision: Comparable {
    let date: Double
    let digest: String
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.date != rhs.date ? lhs.date < rhs.date : lhs.digest < rhs.digest
    }
}

struct CampusSyncEntry {
    let slot: String
    let revision: CampusSyncRevision
    let folder: String
    let name: String
}

enum CampusSyncName {
    static let jsonKinds: Set<String> = ["progress", "folder", "deleted", "rename", "lecturenote", "bookmark", "excourse", "exitem"]

    private static func isLowerHex(_ value: Substring, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func parse(_ name: String) -> (slot: String, revision: CampusSyncRevision)? {
        guard name.hasSuffix(".json"), name.utf8.count < 300 else { return nil }
        let parts = name.dropLast(5).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5 else { return nil }
        let doc = parts[0], kind = String(parts[1]), ext = String(parts[2]), stamp = parts[3], digest = parts[4]
        guard isLowerHex(doc, count: 64), isLowerHex(stamp, count: 16), isLowerHex(digest, count: 64) else { return nil }
        switch kind {
        case "original": guard ext == "pdf" else { return nil }
        case "annotated": guard ext == "pdf" || ext == "goodnotes" else { return nil }
        case "file", "exblob": guard ext == "bin" else { return nil }
        default: guard jsonKinds.contains(kind), ext == "json" else { return nil }
        }
        guard let bits = UInt64(stamp, radix: 16) else { return nil }
        let date = Double(bitPattern: bits)
        guard date.isFinite else { return nil }
        return (String(doc) + "-" + kind + "-" + ext, CampusSyncRevision(date: date, digest: String(digest)))
    }

    /// Newest envelope per slot. Outbox wins ties, as in the USB helper.
    static func newest(_ items: [(folder: String, name: String)]) -> [String: CampusSyncEntry] {
        var found: [String: CampusSyncEntry] = [:]
        for item in items {
            guard let key = parse(item.name) else { continue }
            if let current = found[key.slot] {
                if key.revision < current.revision { continue }
                if key.revision == current.revision && item.folder != "outbox" { continue }
            }
            found[key.slot] = CampusSyncEntry(slot: key.slot, revision: key.revision, folder: item.folder, name: item.name)
        }
        return found
    }

    /// Names the peer has that are newer than (or missing from) the local spool.
    static func wanted(local: [String: CampusSyncEntry], peer: [String]) -> [String] {
        newest(peer.map { (folder: "outbox", name: $0) }).values.compactMap { (remote: CampusSyncEntry) -> String? in
            if let mine = local[remote.slot], !(mine.revision < remote.revision) { return nil }
            return remote.name
        }.sorted()
    }
}

// MARK: - Envelope verification (generic part of `verify` in campus_usb.py)

enum CampusSyncError: LocalizedError {
    case invalid(String), closed, protocolError(String), timeout
    var errorDescription: String? {
        switch self {
        case .invalid(let reason): return "Rejected file: " + reason
        case .closed: return "Connection closed."
        case .protocolError(let reason): return "Sync protocol error: " + reason
        case .timeout: return "The other device stopped responding."
        }
    }
}

enum CampusSyncEnvelope {
    static let maxEnvelope = 96_000_000
    static let maxData = 64_000_000

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func verify(name: String, blob: Data) throws {
        guard blob.count <= maxEnvelope, CampusSyncName.parse(name) != nil else { throw CampusSyncError.invalid("name or size") }
        guard let body = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
              let documentID = body["documentID"] as? String, body["title"] is String,
              let version = body["version"] as? [String: Any],
              let digest = version["digest"] as? String, let kind = version["kind"] as? String,
              let ext = version["ext"] as? String, let dateNumber = version["date"] as? NSNumber,
              version["device"] is String,
              let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded) else {
            throw CampusSyncError.invalid("malformed envelope")
        }
        let date = dateNumber.doubleValue
        guard date.isFinite else { throw CampusSyncError.invalid("date") }
        let expected = documentID + "-" + kind + "-" + ext + "-" + String(format: "%016llx", date.bitPattern) + "-" + digest + ".json"
        guard expected == name else { throw CampusSyncError.invalid("name does not match contents") }
        guard data.count <= maxData, !data.isEmpty || kind == "file" || kind == "exblob" else { throw CampusSyncError.invalid("payload size") }
        guard sha256(data) == digest else { throw CampusSyncError.invalid("checksum mismatch") }
        if ext == "pdf", data.prefix(1024).range(of: Data("%PDF-".utf8)) == nil { throw CampusSyncError.invalid("not a PDF") }
        let limit: Int?
        switch kind {
        case "progress", "deleted": limit = 4096
        case "folder", "rename", "excourse": limit = 8192
        case "exitem": limit = 16384
        case "bookmark": limit = 2_000_000
        case "lecturenote": limit = 8_000_000
        default: limit = nil
        }
        if let limit, blob.count > limit { throw CampusSyncError.invalid(kind + " envelope too large") }
        // Kind-specific contents are checked again by the importers in CampusNotes.swift.
    }
}

// MARK: - Spool access (the same folders the USB helper uses)

enum CampusSyncSpool {
    static var root: URL {
        #if os(iOS)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusStream/CampusStreamUSB", isDirectory: true)
        #endif
    }
    static var outbox: URL { root.appendingPathComponent("outbox", isDirectory: true) }
    static var inbox: URL { root.appendingPathComponent("inbox", isDirectory: true) }

    static func inventory() -> [String: CampusSyncEntry] {
        var items: [(folder: String, name: String)] = []
        let fm = FileManager.default
        for (folder, url) in [("outbox", outbox), ("inbox", inbox)] {
            guard let files = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { continue }
            for file in files {
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                items.append((folder, file.lastPathComponent))
            }
        }
        return CampusSyncName.newest(items)
    }

    /// Short summary of an inventory; equal fingerprints mean equal content.
    static func fingerprint(_ inventory: [String: CampusSyncEntry]) -> String {
        CampusSyncEnvelope.sha256(Data(inventory.values.map(\.name).sorted().joined(separator: "\n").utf8))
    }

    static func read(_ name: String) -> Data? {
        guard CampusSyncName.parse(name) != nil else { return nil }
        for folder in [outbox, inbox] {
            let url = folder.appendingPathComponent(name, isDirectory: false)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? .max) <= CampusSyncEnvelope.maxEnvelope else { continue }
            if let data = try? Data(contentsOf: url) { return data }
        }
        return nil
    }

    /// Writes a verified envelope into the inbox atomically and removes older
    /// envelopes for the same slot, like the USB helper does.
    static func store(_ name: String, blob: Data) throws {
        guard let key = CampusSyncName.parse(name) else { throw CampusSyncError.invalid("name") }
        let fm = FileManager.default
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = inbox.appendingPathComponent(name, isDirectory: false)
        if !fm.fileExists(atPath: target.path) {
            let temp = inbox.appendingPathComponent(".partial-" + UUID().uuidString.lowercased(), isDirectory: false)
            defer { try? fm.removeItem(at: temp) }
            try blob.write(to: temp, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            do { try fm.moveItem(at: temp, to: target) } catch {
                // Another transport may have delivered the same envelope meanwhile.
                guard fm.fileExists(atPath: target.path) else { throw error }
            }
        }
        for file in (try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? [] {
            guard let other = CampusSyncName.parse(file.lastPathComponent),
                  other.slot == key.slot, other.revision < key.revision else { continue }
            try? fm.removeItem(at: file)
        }
    }
}

// MARK: - Pairing

struct CampusWiFiGroup {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ") // Crockford base32
    static let length = 20 // 100 random bits

    let code: String
    let psk: SymmetricKey
    let tag: String

    init?(code raw: String) {
        guard let code = Self.normalize(raw) else { return nil }
        self.code = code
        let material = SymmetricKey(data: Data(code.utf8))
        let salt = Data("CampusStream Wi-Fi sync v1".utf8)
        psk = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: Data("tls-psk".utf8), outputByteCount: 32)
        let tagKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: Data("bonjour-group".utf8), outputByteCount: 8)
        tag = tagKey.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }

    static func normalize(_ raw: String) -> String? {
        var result = ""
        for character in raw.uppercased() {
            switch character {
            case "-", " ", "\n", "\t": continue
            case "O": result.append("0")
            case "I", "L": result.append("1")
            default:
                guard alphabet.contains(character) else { return nil }
                result.append(character)
            }
        }
        return result.count == length ? result : nil
    }

    static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<length).map { _ in UInt8.random(in: 0...255) }
        }
        return String(bytes.map { alphabet[Int($0 & 31)] })
    }

    var formatted: String {
        stride(from: 0, to: code.count, by: 4).map { start -> String in
            let a = code.index(code.startIndex, offsetBy: start)
            return String(code[a..<code.index(a, offsetBy: 4)])
        }.joined(separator: "-")
    }

    func parameters(peerToPeer: Bool = true) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = psk.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("CampusStream-WiFi-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, key as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.connectionTimeout = 15
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = peerToPeer
        return parameters
    }
}

/// The pairing code is a secret, so it is kept in Application Support with
/// owner-only permissions, never in the Documents folder that Finder shares.
enum CampusWiFiStorage {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusStream/WiFiSync", isDirectory: true)
    }
    static var codeFile: URL { folder.appendingPathComponent("pairing-code", isDirectory: false) }

    static func load() -> CampusWiFiGroup? {
        guard let data = try? Data(contentsOf: codeFile), data.count < 128,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return CampusWiFiGroup(code: text)
    }

    static func save(_ group: CampusWiFiGroup?) throws {
        let fm = FileManager.default
        guard let group else {
            if fm.fileExists(atPath: codeFile.path) { try fm.removeItem(at: codeFile) }
            return
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if os(iOS)
        try Data(group.code.utf8).write(to: codeFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try Data(group.code.utf8).write(to: codeFile, options: .atomic)
        #endif
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: codeFile.path)
    }

    static var deviceID: String {
        if let saved = UserDefaults.standard.string(forKey: "CampusWiFi.deviceID"), saved.count == 32 { return saved }
        let created = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(created, forKey: "CampusWiFi.deviceID")
        return created
    }

    @MainActor static var deviceName: String {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        return "Mac"
        #endif
    }
}

// MARK: - One exchange with one peer

/// Wire format: [type: UInt8][length: UInt32 big-endian][payload].
/// Both sides send HELLO and INVENTORY, then REQUEST the envelopes that are
/// newer on the other side, transfer them in both directions at once, and
/// finish with DONE.
/// Thread-safe "only the first caller wins" flag for one-shot continuations.
final class CampusOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

final class CampusWiFiSession: @unchecked Sendable {
    enum Kind: UInt8 { case hello = 1, inventory = 2, request = 3, file = 4, missing = 5, done = 6, unchanged = 7 }
    struct Outcome {
        var peerID: String?
        var peerName: String?
        var received = 0
        var sent = 0
        var rejected = 0
        var skipped = false
        var fingerprints: CampusWiFiPair?
    }

    let connection: NWConnection
    let initiator: Bool
    private let deviceID: String
    private let deviceName: String
    private let queue: DispatchQueue
    private let lastSeen: [String: CampusWiFiPair]
    private let lock = NSLock()
    private var lastActivity = Date()
    private var peerID: String?
    var knownPeerID: String? {
        get { lock.lock(); defer { lock.unlock() }; return peerID }
        set { lock.lock(); peerID = newValue; lock.unlock() }
    }

    init(connection: NWConnection, initiator: Bool, deviceID: String, deviceName: String, peerID: String? = nil,
         lastSeen: [String: CampusWiFiPair] = [:]) {
        self.lastSeen = lastSeen
        self.connection = connection
        self.initiator = initiator
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.peerID = peerID
        self.queue = DispatchQueue(label: "de.lecturestream.wifisync.session")
    }

    func cancel() { connection.cancel() }

    private func touch() { lock.lock(); lastActivity = Date(); lock.unlock() }
    private var idle: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastActivity) }

    func run() async -> Result<Outcome, Error> {
        let watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                if self.idle > 60 { self.connection.cancel(); return }
            }
        }
        defer { watchdog.cancel(); connection.cancel() }
        do { return .success(try await exchange()) } catch { return .failure(error) }
    }

    private func exchange() async throws -> Outcome {
        try await ready()
        var outcome = Outcome()
        let local = CampusSyncSpool.inventory()
        let names = local.values.map(\.name).sorted()
        let mine = CampusSyncSpool.fingerprint(local)
        let hello = try JSONSerialization.data(withJSONObject: ["v": 2, "d": deviceID, "n": deviceName, "f": mine] as [String: Any])
        try await send(.hello, hello)

        let (helloKind, peerHello) = try await receiveMessage()
        guard helloKind == .hello,
              let info = try? JSONSerialization.jsonObject(with: peerHello) as? [String: Any],
              (info["v"] as? NSNumber)?.intValue == 2,
              let peerID = info["d"] as? String, peerID.count == 32, peerID != deviceID,
              let theirs = info["f"] as? String, theirs.count == 64 else {
            throw CampusSyncError.protocolError("unexpected greeting")
        }
        outcome.peerID = peerID
        if knownPeerID == nil { knownPeerID = peerID }
        outcome.peerName = (info["n"] as? String).map { String($0.prefix(40)) }
        let pair = CampusWiFiPair(mine: mine, theirs: theirs)
        outcome.fingerprints = pair

        // Skip the file lists when both sides already hold the same files, or
        // nothing changed on either side since the last exchange. Each side
        // decides for itself; if only one says "unchanged", it sends its list after all.
        let unchanged = mine == theirs || lastSeen[peerID] == pair
        if unchanged { try await send(.unchanged, Data()) }
        else { try await send(.inventory, try JSONSerialization.data(withJSONObject: names)) }
        let (firstKind, firstPayload) = try await receiveMessage()
        let peerList: [String]?
        switch firstKind {
        case .unchanged: peerList = nil
        case .inventory: peerList = try decodeList(firstPayload)
        default: throw CampusSyncError.protocolError("expected inventory")
        }
        if unchanged && peerList == nil {
            outcome.skipped = true
            try await send(.done, Data())
            let (finalKind, _) = try await receiveMessage()
            guard finalKind == .done else { throw CampusSyncError.protocolError("missing end of exchange") }
            return outcome
        }
        if unchanged { try await send(.inventory, try JSONSerialization.data(withJSONObject: names)) }
        let peerNames: [String]
        if let peerList { peerNames = peerList } else { peerNames = try await receiveList(.inventory) }
        let wants = CampusSyncName.wanted(local: local, peer: peerNames)
        try await send(.request, try JSONSerialization.data(withJSONObject: wants))
        let requested = try await receiveList(.request)
        guard requested.count <= 50_000 else { throw CampusSyncError.protocolError("request too large") }

        // Both directions run at once. If either fails, cancelling the
        // connection makes the other one fail immediately too.
        async let sentCount = failFast { try await self.serve(requested) }
        async let receivedCounts = failFast { try await self.collect(wants) }
        let sent = try await sentCount
        let (received, rejected) = try await receivedCounts
        outcome.sent = sent
        outcome.received = received
        outcome.rejected = rejected

        try await send(.done, Data())
        let (finalKind, _) = try await receiveMessage()
        guard finalKind == .done else { throw CampusSyncError.protocolError("missing end of exchange") }
        return outcome
    }

    private func failFast<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch { connection.cancel(); throw error }
    }

    private func serve(_ names: [String]) async throws -> Int {
        var sent = 0
        for name in names {
            let nameData = Data(name.utf8)
            guard CampusSyncName.parse(name) != nil, let blob = CampusSyncSpool.read(name) else {
                try await send(.missing, nameData)
                continue
            }
            var prefix = Data()
            var nameLength = UInt16(nameData.count).bigEndian
            prefix.append(Data(bytes: &nameLength, count: 2))
            prefix.append(nameData)
            try await send(.file, prefix, then: blob)
            sent += 1
        }
        return sent
    }

    private func collect(_ wants: [String]) async throws -> (Int, Int) {
        var pending = Set(wants)
        var received = 0, rejected = 0
        while !pending.isEmpty {
            let (kind, payload) = try await receiveMessage()
            switch kind {
            case .missing:
                guard let name = String(data: payload, encoding: .utf8), pending.remove(name) != nil else {
                    throw CampusSyncError.protocolError("unexpected missing notice")
                }
            case .file:
                guard payload.count > 2 else { throw CampusSyncError.protocolError("short file message") }
                let length = Int(payload[payload.startIndex]) << 8 | Int(payload[payload.startIndex + 1])
                let nameEnd = payload.startIndex + 2 + length
                guard payload.count >= 2 + length,
                      let name = String(data: payload[(payload.startIndex + 2)..<nameEnd], encoding: .utf8),
                      pending.remove(name) != nil else { throw CampusSyncError.protocolError("unrequested file") }
                let blob = Data(payload[nameEnd...])
                do {
                    try CampusSyncEnvelope.verify(name: name, blob: blob)
                    try CampusSyncSpool.store(name, blob: blob)
                    received += 1
                } catch { rejected += 1 }
            default:
                throw CampusSyncError.protocolError("unexpected message")
            }
        }
        return (received, rejected)
    }

    private func receiveList(_ expected: Kind) async throws -> [String] {
        let (kind, payload) = try await receiveMessage()
        guard kind == expected else { throw CampusSyncError.protocolError("unexpected message") }
        return try decodeList(payload)
    }

    private func decodeList(_ payload: Data) throws -> [String] {
        guard let list = try? JSONSerialization.jsonObject(with: payload) as? [String] else {
            throw CampusSyncError.protocolError("malformed list")
        }
        return list
    }

    // MARK: Connection plumbing

    private func ready() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = CampusOnce()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error): if once.claim() { continuation.resume(throwing: error) }
                case .cancelled: if once.claim() { continuation.resume(throwing: CampusSyncError.closed) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
        touch()
    }

    private func receiveExactly(_ count: Int) async throws -> Data {
        if count == 0 { return Data() }
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: CampusSyncError.closed) }
            }
        }
        touch()
        return data
    }

    private func receiveMessage() async throws -> (Kind, Data) {
        let header = try await receiveExactly(5)
        guard let kind = Kind(rawValue: header[header.startIndex]) else { throw CampusSyncError.protocolError("unknown message") }
        let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        let limit = kind == .file ? CampusSyncEnvelope.maxEnvelope + 1024 : 16_000_000
        guard length <= limit else { throw CampusSyncError.protocolError("message too large") }
        return (kind, try await receiveExactly(length))
    }

    private func send(_ kind: Kind, _ payload: Data, then extra: Data? = nil) async throws {
        var header = Data([kind.rawValue])
        var length = UInt32(payload.count + (extra?.count ?? 0)).bigEndian
        header.append(Data(bytes: &length, count: 4))
        header.append(payload)
        try await write(header)
        if let extra { try await write(extra) }
    }

    private func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        touch()
    }
}

// MARK: - Discovery, listening and scheduling

/// Fingerprints of both inventories from the last exchange with a peer.
struct CampusWiFiPair: Equatable, Sendable {
    let mine: String
    let theirs: String
}

@MainActor final class CampusWiFiSync: ObservableObject {
    static let shared = CampusWiFiSync()
    static let serviceType = "_campusstream._tcp"

    struct Peer: Identifiable, Equatable {
        let id: String
        var name: String
        var nearby: Bool
        var lastSync: Date?
        var detail: String
    }

    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "CampusWiFi.enabled")
    @Published private(set) var group: CampusWiFiGroup? = CampusWiFiStorage.load()
    @Published private(set) var status = ""
    @Published private(set) var peers: [Peer] = []

    // Scheduling: sync soon after a change, back off while nothing happens.
    private static let tick: UInt64 = 10_000_000_000
    private static let shortInterval: TimeInterval = 30
    private static let longestInterval: TimeInterval = 300
    // iOS stops peer-to-peer (AWDL) discovery after this long without peers.
    private static let peerToPeerWindow: TimeInterval = 180
    // In Low Power Mode, Sync now keeps Wi-Fi sync running for this long.
    private static let manualWindow: TimeInterval = 90

    private let deviceID = CampusWiFiStorage.deviceID
    private let queue = DispatchQueue(label: "de.lecturestream.wifisync")
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var endpoints: [String: NWEndpoint] = [:]
    private var sessions: [ObjectIdentifier: CampusWiFiSession] = [:]
    private var nextAttempt: [String: Date] = [:]
    private var interval: [String: TimeInterval] = [:]
    private var lastSeen: [String: CampusWiFiPair] = [:]
    private var localFingerprint: String?
    private var scheduler: Task<Void, Never>?
    private var active = false
    private var peerToPeer = true
    private var peerToPeerUntil = Date.distantPast
    private var manualUntil = Date.distantPast
    private var powerObserver: NSObjectProtocol?

    private init() {
        if group == nil && enabled { enabled = false }
        status = enabled ? "Starting…" : "Wi-Fi sync is off."
        powerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.powerStateChanged() }
        }
    }

    var shortID: String { String(deviceID.prefix(4)) }

    // Only iPhone and iPad pause in Low Power Mode. The Mac keeps syncing so
    // phones can always find it; it is usually plugged in or has battery to spare.
    private var lowPower: Bool {
        #if os(iOS)
        return ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
        return false
        #endif
    }
    private var allowedToRun: Bool { !lowPower || manualUntil > Date() }

    // MARK: Settings

    private var activeWindows = Set<UUID>()

    /// Each window reports its own state; sync runs while any window is active.
    func setActive(_ value: Bool, window: UUID) {
        if value { activeWindows.insert(window) } else { activeWindows.remove(window) }
        setActive(!activeWindows.isEmpty)
    }

    func setActive(_ value: Bool) {
        let wasActive = active
        guard value != wasActive || value else { return }
        active = value
        guard value else { stop(); return }
        if !wasActive {
            // Coming to the foreground: look everywhere again and sync soon.
            wakePeerToPeer()
            nextAttempt.removeAll()
        }
        start()
    }

    func setEnabled(_ value: Bool) {
        guard !value || group != nil else { status = "Create or enter a pairing code first."; return }
        enabled = value
        UserDefaults.standard.set(value, forKey: "CampusWiFi.enabled")
        if value { CampusSyncHooks.enableSpool() }
        stop()
        if value { wakePeerToPeer(); start() } else { status = "Wi-Fi sync is off." }
    }

    func createCode() { _ = use(CampusWiFiGroup.generate()) }

    @discardableResult func use(_ code: String) -> Bool {
        guard let new = CampusWiFiGroup(code: code) else { status = "That pairing code is not valid. It has 20 letters and digits."; return false }
        do { try CampusWiFiStorage.save(new) } catch { status = "Could not save the pairing code: " + error.localizedDescription; return false }
        group = new
        peers = []
        lastSeen.removeAll()
        setEnabled(true)
        return true
    }

    func forget() {
        try? CampusWiFiStorage.save(nil)
        group = nil
        peers = []
        lastSeen.removeAll()
        setEnabled(false)
        status = "Pairing removed. This device no longer syncs over Wi-Fi."
    }

    func syncNow() {
        guard enabled, group != nil else { return }
        if lowPower { manualUntil = Date().addingTimeInterval(Self.manualWindow) }
        CampusSyncHooks.tick()
        // A manual sync always compares full inventories again.
        lastSeen.removeAll()
        nextAttempt.removeAll()
        wakePeerToPeer()
        start()
        attemptSyncs()
        if endpoints.isEmpty { status = "Looking for paired devices…" }
    }

    // MARK: Lifecycle

    private func start() {
        guard enabled, active, let group, listener == nil else { return }
        guard allowedToRun else {
            status = "Paused in Low Power Mode. Tap Sync now to sync once."
            return
        }
        guard CampusSyncHooks.spoolEnabled else {
            status = "Turn on automatic synchronization above to share notes."
            scheduler?.cancel()
            scheduler = Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.tick)
                if !Task.isCancelled { self?.start() }
            }
            return
        }
        do {
            let listener = try NWListener(using: group.parameters(peerToPeer: peerToPeer))
            let txt = NWTXTRecord(["v": "2", "d": deviceID, "g": group.tag, "n": CampusWiFiStorage.deviceName])
            listener.service = NWListener.Service(name: "CampusStream-" + String(deviceID.prefix(12)), type: Self.serviceType, domain: nil, txtRecord: txt)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerChanged(state) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: queue)
            self.listener = listener

            let browseParameters = NWParameters()
            browseParameters.includePeerToPeer = peerToPeer
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: browseParameters)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor in self?.update(results) }
            }
            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.browserChanged(state) }
            }
            browser.start(queue: queue)
            self.browser = browser
            if endpoints.isEmpty { status = peerToPeer ? "Looking for paired devices…" : "Looking for paired devices on this network…" }
        } catch {
            status = "Wi-Fi sync could not start: " + error.localizedDescription
            return
        }
        scheduler?.cancel()
        scheduler = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.tick)
                guard !Task.isCancelled else { return }
                await self?.periodic()
            }
        }
    }

    private func stop() {
        scheduler?.cancel(); scheduler = nil
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        endpoints.removeAll()
        for index in peers.indices { peers[index].nearby = false }
        // Running exchanges are allowed to finish; on iOS they hold a short background task.
    }

    private func restart() {
        stop()
        start()
    }

    /// Turns peer-to-peer Wi-Fi back on for a while (foreground, Sync now, local changes).
    private func wakePeerToPeer() {
        peerToPeerUntil = Date().addingTimeInterval(Self.peerToPeerWindow)
        if !peerToPeer {
            peerToPeer = true
            if listener != nil { restart() }
        }
    }

    private func powerStateChanged() {
        guard enabled, active else { return }
        if allowedToRun { start() } else {
            stop()
            status = "Paused in Low Power Mode. Tap Sync now to sync once."
        }
    }

    private func periodic() async {
        guard enabled, active, listener != nil else { return }
        if !allowedToRun {
            stop()
            status = "Paused in Low Power Mode. Tap Sync now to sync once."
            return
        }
        // Reading two local folder listings is cheap; it tells us whether
        // anything here changed since the last check.
        let fingerprint = await Task.detached(priority: .utility) {
            CampusSyncSpool.fingerprint(CampusSyncSpool.inventory())
        }.value
        if let previous = localFingerprint, previous != fingerprint {
            nextAttempt.removeAll()
            wakePeerToPeer()
        }
        localFingerprint = fingerprint
        #if os(iOS)
        // AWDL costs battery. Stop it when nobody has been around for a while;
        // normal-network discovery continues.
        if peerToPeer, endpoints.isEmpty, sessions.isEmpty, Date() > peerToPeerUntil {
            peerToPeer = false
            restart()
            return
        }
        #endif
        attemptSyncs()
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .failed(let error):
            status = "Wi-Fi sync stopped: " + error.localizedDescription
            listener?.cancel(); listener = nil
            browser?.cancel(); browser = nil
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.tick)
                self?.start()
            }
        case .waiting(let error):
            status = "Waiting for the network (" + error.localizedDescription + "). Check that Local Network access is allowed for CampusStream."
        default: break
        }
    }

    private func browserChanged(_ state: NWBrowser.State) {
        if case .failed(let error) = state { status = "Device discovery failed: " + error.localizedDescription }
        if case .waiting(let error) = state {
            status = "Device discovery is waiting (" + error.localizedDescription + "). Allow Local Network access for CampusStream in Settings › Privacy & Security."
        }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        guard let group else { return }
        var found: [String: NWEndpoint] = [:]
        for result in results {
            guard case .bonjour(let txt) = result.metadata,
                  txt["v"] == "2", txt["g"] == group.tag,
                  let id = txt["d"], id.count == 32, id != deviceID else { continue }
            found[id] = result.endpoint
            let name = txt["n"].map { String($0.prefix(20)) } ?? "Device"
            if let index = peers.firstIndex(where: { $0.id == id }) {
                peers[index].nearby = true
                peers[index].name = name
            } else {
                peers.append(Peer(id: id, name: name, nearby: true, lastSync: nil, detail: "Found"))
            }
            // A device that just appeared is synced right away.
            if endpoints[id] == nil { nextAttempt[id] = nil }
        }
        for index in peers.indices where found[peers[index].id] == nil { peers[index].nearby = false }
        endpoints = found
        if !found.isEmpty { peerToPeerUntil = max(peerToPeerUntil, Date().addingTimeInterval(Self.peerToPeerWindow)) }
        if found.isEmpty, sessions.isEmpty { status = "Looking for paired devices…" }
        attemptSyncs()
    }

    private func isBusy(with peerID: String) -> Bool {
        sessions.values.contains { $0.knownPeerID == peerID }
    }

    private func attemptSyncs() {
        guard enabled, active, allowedToRun, let group else { return }
        let now = Date()
        let due = endpoints.filter { id, _ in !isBusy(with: id) && (nextAttempt[id] ?? .distantPast) <= now }
        guard !due.isEmpty else { return }
        CampusSyncHooks.tick()
        for (peerID, endpoint) in due {
            // Reserve the slot now; finished() sets the real next time.
            nextAttempt[peerID] = now.addingTimeInterval(Self.shortInterval)
            let connection = NWConnection(to: endpoint, using: group.parameters(peerToPeer: peerToPeer))
            launch(CampusWiFiSession(connection: connection, initiator: true, deviceID: deviceID,
                                     deviceName: CampusWiFiStorage.deviceName, peerID: peerID, lastSeen: lastSeen))
        }
    }

    private func accept(_ connection: NWConnection) {
        guard enabled, group != nil, sessions.count < 8 else { connection.cancel(); return }
        launch(CampusWiFiSession(connection: connection, initiator: false, deviceID: deviceID,
                                 deviceName: CampusWiFiStorage.deviceName, lastSeen: lastSeen))
    }

    private func launch(_ session: CampusWiFiSession) {
        let key = ObjectIdentifier(session)
        sessions[key] = session
        if let id = session.knownPeerID, let index = peers.firstIndex(where: { $0.id == id }) {
            peers[index].detail = "Syncing…"
        }
        #if os(iOS)
        let background = CampusBackgroundTask()
        background.begin { session.cancel() }
        #endif
        Task.detached { [self] in
            let result = await session.run()
            await self.finished(key, session: session, result: result)
            #if os(iOS)
            await background.end()
            #endif
        }
    }

    private func scheduleNext(_ id: String, changed: Bool) {
        let current = interval[id] ?? Self.shortInterval
        let next = changed ? Self.shortInterval : min(Self.longestInterval, current * 2)
        interval[id] = next
        nextAttempt[id] = Date().addingTimeInterval(next)
    }

    private func finished(_ key: ObjectIdentifier, session: CampusWiFiSession, result: Result<CampusWiFiSession.Outcome, Error>) {
        sessions[key] = nil
        switch result {
        case .success(let outcome):
            guard let id = outcome.peerID else { return }
            let changed = outcome.received > 0 || outcome.sent > 0
            // Rejected files are offered again next time, so only remember clean exchanges.
            if let pair = outcome.fingerprints, outcome.rejected == 0 { lastSeen[id] = pair } else { lastSeen[id] = nil }
            scheduleNext(id, changed: changed)
            var detail = changed ? "Received \(outcome.received), sent \(outcome.sent)" : "Up to date"
            if outcome.rejected > 0 { detail += ", \(outcome.rejected) rejected" }
            if let index = peers.firstIndex(where: { $0.id == id }) {
                peers[index].lastSync = Date()
                peers[index].detail = detail
                if let name = outcome.peerName { peers[index].name = name }
            } else {
                peers.append(Peer(id: id, name: outcome.peerName ?? "Device", nearby: endpoints[id] != nil, lastSync: Date(), detail: detail))
            }
            status = "Last Wi-Fi sync: " + Date().formatted(date: .omitted, time: .standard)
            if outcome.received > 0 { CampusSyncHooks.tick() }
        case .failure(let error):
            guard session.initiator, let id = session.knownPeerID else { return }
            scheduleNext(id, changed: false)
            if let index = peers.firstIndex(where: { $0.id == id }) {
                // A handshake failure usually means the other device has a different pairing code.
                peers[index].detail = "Sync failed: " + error.localizedDescription
            }
        }
    }
}

#if os(iOS)
/// Lets a running exchange finish for a short time after the app leaves the
/// foreground. iOS ends it early if needed; the exchange is then cancelled.
final class CampusBackgroundTask: @unchecked Sendable {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    @MainActor func begin(onExpire: @escaping @Sendable () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "CampusStream Wi-Fi sync") { [weak self] in
            onExpire()
            MainActor.assumeIsolated { self?.end() }
        }
    }
    @MainActor func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif

// MARK: - SwiftUI

/// Starts and stops Wi-Fi sync with the app. On iOS it only runs while
/// CampusStream is in the foreground; on the Mac while the app is open.
@MainActor struct CampusWiFiObserver: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @State private var window = UUID()
    func body(content: Content) -> some View {
        content
            .onAppear { update(phase) }
            .onChange(of: phase) { _, value in update(value) }
            .onDisappear {
                // A closed iPad window must not keep sync running for the others.
                // The Mac keeps syncing while the app runs, even with no window open.
                #if os(iOS)
                CampusWiFiSync.shared.setActive(false, window: window)
                #endif
            }
    }
    private func update(_ value: ScenePhase) {
        #if os(iOS)
        CampusWiFiSync.shared.setActive(value == .active, window: window)
        #else
        CampusWiFiSync.shared.setActive(true, window: window)
        #endif
    }
}

@MainActor struct CampusWiFiSyncSection: View {
    @ObservedObject private var sync = CampusWiFiSync.shared
    @State private var entered = ""
    @State private var revealed = false
    @State private var confirmForget = false

    var body: some View {
        Section("Wi-Fi synchronization") {
            if let group = sync.group {
                Toggle("Sync with paired devices over Wi-Fi", isOn: Binding(get: { sync.enabled }, set: { sync.setEnabled($0) }))
                HStack {
                    Text("Pairing code")
                    Spacer()
                    Text(revealed ? group.formatted : "••••-••••-••••-••••-••••")
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    Button(revealed ? "Hide" : "Show") { revealed.toggle() }.buttonStyle(.borderless)
                }
                Text("Enter this code on your other iPhone, iPad or Mac. Anyone with the code can sync with this device, so keep it private.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Sync now") { sync.syncNow() }.disabled(!sync.enabled)
                if !sync.peers.isEmpty {
                    ForEach(sync.peers) { peer in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Image(systemName: peer.nearby ? "wifi" : "wifi.slash").foregroundStyle(peer.nearby ? Color.green : Color.secondary)
                                Text(peer.name + " · " + String(peer.id.prefix(4)))
                            }
                            Text(peer.detail + (peer.lastSync.map { " · " + $0.formatted(date: .omitted, time: .shortened) } ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Remove pairing from this device", role: .destructive) { confirmForget = true }
                    .confirmationDialog("Stop Wi-Fi sync on this device?", isPresented: $confirmForget) {
                        Button("Remove pairing", role: .destructive) { sync.forget() }
                    } message: {
                        Text("Notes already synced stay on this device. To pair again, enter the code from another device or create a new one.")
                    }
            } else {
                Button("Create a pairing code") { sync.createCode() }
                HStack {
                    TextField("Or enter the code from another device", text: $entered)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.characters)
                        #endif
                    Button("Pair") { if sync.use(entered) { entered = "" } }
                        .disabled(CampusWiFiGroup.normalize(entered) == nil)
                }
                Text("Create a code on one device, then enter it on each of your other devices. They sync directly with each other on the same Wi-Fi, or over Apple's direct device-to-device Wi-Fi when no shared network is available (for example on eduroam).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !sync.status.isEmpty {
                Text(sync.status).font(.caption).foregroundStyle(.secondary)
            }
            Text("Wi-Fi sync uses the same files and rules as USB sync: study notes, annotated PDFs, personal files and folders, reading progress, lecture notes and bookmarks. The connection is encrypted and only paired devices can join. \(platformNote)")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var platformNote: String {
        #if os(iOS)
        return "iOS only allows syncing while CampusStream is open, plus a short time after you leave it. Automatic sync pauses in Low Power Mode; Sync now still works."
        #else
        return "The Mac syncs whenever CampusStream is running, also in Low Power Mode."
        #endif
    }
}
