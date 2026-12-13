import Darwin
import Foundation

@main
struct EditorDraftArchiveTests {
    private static var checks = 0

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("file.txt")
        try "baseline".write(to: path, atomically: true, encoding: .utf8)
        let baseline = try FileSaveCoordinator.read(path: path.path)
        var failures = 0
        for action in ["roundtrip", "normalization", "resave", "records", "load", "insert", "refresh", "invalid", "expiry"] {
            let previousChecks = checks
            do {
                try await run(action, root: root, baseline: baseline)
                print("PASS draft archive \(action): \(checks - previousChecks) checks")
            } catch {
                failures += 1
                fputs("FAIL draft archive \(action): \(error)\n", stderr)
            }
        }
        print("Editor draft archive: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }

    private static func check(_ condition: Bool, _ label: String) throws {
        checks += 1
        guard condition else { throw NSError(domain: "EditorDraftArchiveTests", code: 1, userInfo: [NSLocalizedDescriptionKey: label]) }
    }

    private static func file(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id.uuidString.lowercased()).json")
    }

    private static func orderedIDs(in directory: URL) throws -> [UUID] {
        guard let stream = opendir(directory.path) else { throw POSIXError(.EIO) }
        defer { closedir(stream) }
        var ids: [UUID] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))) { ids.append(id) }
        }
        return ids
    }

    private static func timestamp(_ url: URL, seconds: Int, nanoseconds: Int) throws {
        var times = [timespec(tv_sec: seconds, tv_nsec: nanoseconds), timespec(tv_sec: seconds, tv_nsec: nanoseconds)]
        guard utimensat(AT_FDCWD, url.path, &times, 0) == 0 else { throw POSIXError(.EIO) }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.EIO) }
        guard info.st_mtimespec.tv_sec == seconds && info.st_mtimespec.tv_nsec == nanoseconds else {
            throw NSError(
                domain: "EditorDraftArchiveTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "fixture did not preserve the exact subsecond modification time"])
        }
    }

    private static func resave(at path: URL) throws {
        try Data("editable".utf8).write(to: path)
        var baseline = try FileSaveCoordinator.read(path: path.path)
        func save(_ text: String, expectingConflict: Bool = false, _ label: String) throws {
            switch try FileSaveCoordinator.save(text: text, path: path.path, baseline: baseline, protectionEnabled: true) {
            case .saved(let snapshot):
                try check(!expectingConflict, label)
                baseline = snapshot
            case .conflict: try check(expectingConflict, label)
            }
        }

        let limit = FileSaveCoordinator.maxBytes
        for size in [limit - 1, limit, limit + 1] {
            try save(String(repeating: "x", count: size), "growing a file to \(size) bytes succeeds")
            let reopened = try FileSaveCoordinator.read(path: path.path)
            try check(reopened.size == size && reopened.data?.count == (size <= limit ? size : nil), "ordinary reads keep the size limit")
            try save("short", "shrinking an unchanged \(size)-byte file should not conflict")
            try check(try Data(contentsOf: path) == Data("short".utf8), "the second save replaces all \(size) bytes")
        }

        let large = String(repeating: "x", count: limit + 1)
        try save(large, "saving past the limit succeeds")
        let identity = baseline.identity
        try save(large, "saving identical large content succeeds")
        try check(baseline.identity == identity, "saving identical large content does not replace the file")
        let writer = try FileHandle(forWritingTo: path)
        try writer.seek(toOffset: UInt64(limit))
        try writer.write(contentsOf: Data("y".utf8))
        try writer.close()
        try timestamp(path, seconds: Int(baseline.modificationSeconds), nanoseconds: Int(baseline.modificationNanoseconds))
        try save("short", expectingConflict: true, "a same-size edit past the limit conflicts even with the original timestamp")
        try check(try Data(contentsOf: path).last == UInt8(ascii: "y"), "the external last byte survives the conflict")

        try Data(large.utf8).write(to: path, options: .atomic)
        try timestamp(path, seconds: Int(baseline.modificationSeconds), nanoseconds: Int(baseline.modificationNanoseconds))
        try save("short", expectingConflict: true, "replacement by identical large content still conflicts")
    }

    private static func run(_ action: String, root: URL, baseline: FileSaveSnapshot) async throws {
        if action == "resave" { return try resave(at: root.appendingPathComponent("resave.txt")) }
        let directory = root.appendingPathComponent(action)
        let archive = EditorDraftArchive(directory: directory, enabled: true)
        func record(_ id: UUID = UUID(), text: String = "unsaved draft") -> EditorDraftRecord {
            EditorDraftRecord(id: id, source: .file(path: baseline.destinationPath), text: text, baseline: baseline)
        }
        if action == "roundtrip" {
            try check(try await archive.records().isEmpty, "a missing archive lists no drafts")
            let draft = record(text: "unsaved 中文 😀")
            try archive.flush([draft])
            try check(try await archive.load(draft.id)?.text == draft.text, "a single draft round trips its text")
            archive.remove(draft.id)
            try archive.flush()
            try check(try await archive.records().isEmpty, "ordered removal clears the draft")
            return
        }
        if action == "normalization" {
            let path = root.appendingPathComponent("normalization.txt")
            let composed = "Caf\u{E9}"
            let decomposed = "Cafe\u{301}"
            try Data(composed.utf8).write(to: path)
            let snapshot = try FileSaveCoordinator.read(path: path.path)
            let draft = EditorDraftRecord(id: UUID(), source: .file(path: path.path), text: decomposed, baseline: snapshot)
            try check(draft.isValid, "normalization-only edits are valid drafts")
            try archive.flush([draft])
            let restored = try await archive.load(draft.id)
            try check(restored?.text.utf8.elementsEqual(decomposed.utf8) == true, "recovery preserves the exact draft bytes")
            try Data(decomposed.utf8).write(to: path)
            try check(try await archive.load(draft.id) == nil, "an exact match on disk still suppresses recovery")
            return
        }
        let originals = (0 ..< EditorDraftArchive.maximumEntries).map { record(text: "draft \($0)") }
        try archive.flush(originals)
        if ["records", "load", "refresh", "invalid"].contains(action) {
            let extra = record()
            let data = action == "invalid" ? Data("{invalid JSON".utf8) : try JSONEncoder().encode(extra)
            try data.write(to: file(extra.id, in: directory))
            guard chmod(file(extra.id, in: directory).path, 0o600) == 0 else { throw POSIXError(.EIO) }
        }
        let ids = try orderedIDs(in: directory)
        let seconds = Int(Date().timeIntervalSince1970) - 120
        for (index, id) in ids.enumerated() {
            try timestamp(file(id, in: directory), seconds: seconds, nanoseconds: (index + 1) * 20_000_000)
        }
        let oldest = ids.first!
        var expected = Set(ids.dropFirst())
        switch action {
        case "records":
            try check(
                Set(try await archive.records().map(\.id)) == expected, "listing keeps exactly the newest 32 drafts within one second")
        case "load":
            let newest = ids.last!
            try check(try await archive.load(newest)?.id == newest, "loading the newest draft does not evict it")
        case "insert":
            let added = record(text: "newly opened editor")
            expected.insert(added.id)
            try archive.flush([added])
            try check(try await archive.load(added.id)?.text == added.text, "a new draft stays recoverable at capacity")
        case "refresh":
            let refreshed = record(ids.last!, text: "latest keystroke")
            try archive.flush([refreshed])
            try check(try await archive.load(refreshed.id)?.text == refreshed.text, "refreshing a draft preserves its newest text")
        case "invalid":
            expected = Set(originals.map(\.id))
            try check(Set(try await archive.records().map(\.id)) == expected, "invalid JSON cannot displace recoverable drafts")
        case "expiry":
            try timestamp(file(oldest, in: directory), seconds: seconds - Int(EditorDraftArchive.retention), nanoseconds: 900_000_000)
        default: throw POSIXError(.EINVAL)
        }
        try check(Set(try await archive.records().map(\.id)) == expected, "\(action) retains exactly the expected draft IDs")
        let remaining = Set(try orderedIDs(in: directory))
        try check(remaining == expected, "\(action) removes only the required archive file")
        if action != "invalid" {
            try check(!FileManager.default.fileExists(atPath: file(oldest, in: directory).path), "\(action) evicts the oldest draft")
        }
        try check(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy { $0.hasSuffix(".json") },
            "\(action) leaves no unpublished temporary file")
    }
}
