import Darwin
import Foundation
import XCTest
@testable import RangeCommander

// Changes of letter case, swaps, rollback and Undo. Names are compared by their exact bytes, because
// other ways to find an item can ignore letter case. Nothing here can reach the Trash or AppModel.

/// Stands in for the exclusive rename. `body` gets both paths and the real call.
func renameHook(_ body: @escaping (_ source: URL, _ target: URL, _ rename: () -> Int32) -> Int32)
    -> @Sendable (Int32, String, Int32, String) -> Int32 {
    struct Hook: @unchecked Sendable { let body: (URL, URL, () -> Int32) -> Int32 }
    let hook = Hook(body: body), real = FileOperationCalls().renameExclusively
    return { first, source, second, target in
        hook.body(URL(fileURLWithPath: source, isDirectory: false), URL(fileURLWithPath: target, isDirectory: false)) {
            real(first, source, second, target)
        }
    }
}

private enum Kind: CaseIterable { case file, emptyFile, folder, emptyFolder, link }
private enum Action: CaseIterable { case place, rollback, undo }
private enum Moment { case afterPreview, afterStaging, beforeRename, afterRefusal }

/// What the exclusive rename does. Only `real` depends on the volume.
private enum Answer: CaseIterable {
    case real, unsupported, refusesOwnName

    func code(_ source: URL, _ target: URL, _ rename: () -> Int32) -> Int32 {
        switch self {
        case .real: rename()
        case .unsupported: ENOTSUP
        case .refusesOwnName:
            (try? FileObjectIdentity.capture(at: source).matches(at: target)) == true ? EEXIST : rename()
        }
    }
}

extension URL {
    fileprivate var isTemporary: Bool { lastPathComponent.hasPrefix(".mfm-rename-") }
}

private func exact(_ name: String) -> String {
    name.utf8.map { $0 < 0x80 ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
}

private func caught(_ body: () throws -> Void) -> Error? {
    do { try body(); return nil } catch { return error }
}

private func summary(_ error: Error?) -> String {
    switch error {
    case nil: "no error"
    case FileManagerError.destinationExists(let url)?: "exists " + url.lastPathComponent
    case FileManagerError.sourceMissing(let url)?: "missing " + url.lastPathComponent
    case FileManagerError.itemChangedSinceOperation(let url)?: "changed " + url.lastPathComponent
    case FileManagerError.moveFailed(let url, let code)?: "not moved \(url.lastPathComponent) \(code)"
    case FileManagerError.rollbackFailed(let url)?: "not returned " + url.lastPathComponent
    case let failure as LocalCopyExecutionFailure:
        "not returned " + failure.affectedPaths.map(\.lastPathComponent).joined(separator: ", ")
    case let error?: "\((error as NSError).domain) \((error as NSError).code)"
    }
}

/// One folder. System calls create its items, so their names keep the exact bytes.
@MainActor
private struct Fixture {
    let folder: URL

    init(in base: URL) {
        folder = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        XCTAssertEqual(mkdir(folder.path, 0o700), 0)
    }

    func path(_ name: String) -> String { folder.path + "/" + name }
    func url(_ name: String) -> URL { URL(fileURLWithPath: path(name), isDirectory: false) }

    func make(_ kind: Kind, _ name: String, _ contents: String? = nil) {
        switch kind {
        case .file, .emptyFile:
            let text = kind == .file ? contents ?? "contents of " + name : ""
            let descriptor = open(path(name), O_WRONLY | O_CREAT | O_EXCL, 0o600)
            XCTAssertGreaterThanOrEqual(descriptor, 0, "\(name): \(errno)")
            XCTAssertEqual(write(descriptor, text, text.utf8.count), text.utf8.count)
            XCTAssertEqual(close(descriptor), 0)
        case .folder, .emptyFolder:
            XCTAssertEqual(mkdir(path(name), 0o700), 0, "\(name): \(errno)")
            if kind == .folder { make(.file, name + "/child") }
        case .link: XCTAssertEqual(symlink("missing", path(name)), 0, "\(name): \(errno)")
        }
    }

    func move(_ name: String, to newName: String) { XCTAssertEqual(rename(path(name), path(newName)), 0, "\(errno)") }

    /// Every item by its exact name. Only an empty file has no inode here, because exFAT and FAT change it.
    func state(_ path: String? = nil) throws -> [String: String] {
        let path = path ?? folder.path
        var result: [String: String] = [:]
        for name in try listedNames(atPath: path) {
            // exFAT and FAT keep attributes in "._name". None may stay behind with a temporary name.
            if name.utf8.starts(with: "._".utf8), !name.contains(".mfm-rename-"),
               (try? Data(contentsOf: URL(fileURLWithPath: path + "/" + name)).prefix(4)) == Data([0, 5, 22, 7]) { continue }
            var info = stat()
            XCTAssertEqual(lstat(path + "/" + name, &info), 0, "\(name): \(errno)")
            var text = [UInt8](repeating: 0, count: 100)
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                let length = readlink(path + "/" + name, &text, text.count)
                result[exact(name)] = "\(info.st_ino) link \(String(decoding: text.prefix(max(length, 0)), as: UTF8.self))"
            case S_IFDIR: result[exact(name)] = "\(info.st_ino) folder \(try state(path + "/" + name))"
            case _ where info.st_size == 0:
                result[exact(name)] = "\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec) empty"
            default:
                let contents = try Data(contentsOf: URL(fileURLWithPath: path + "/" + name))
                result[exact(name)] = "\(info.st_ino) \(String(decoding: contents, as: UTF8.self))"
            }
        }
        return result
    }

    func plan(_ names: [(String, String)]) -> [RenamePlanItem] {
        names.map { RenamePlanItem(original: url($0.0), candidate: url($0.1), status: .ready) }
    }

    func service(_ history: OperationHistory? = nil, _ answer: Answer = .real,
                 captureSnapshot: ((URL) throws -> FileTreeSnapshot)? = nil,
                 hook: @escaping (URL, URL, () -> Int32) -> Int32 = { _, _, rename in rename() }) -> BatchRenameService {
        BatchRenameService(history: history ?? OperationHistory(), renameExclusively: renameHook { source, target, rename in
            hook(source, target) { answer.code(source, target, rename) }
        }, captureSnapshot: captureSnapshot)
    }
}

extension [String: String] {
    fileprivate func renaming(_ names: [(String, String)]) -> Self {
        Dictionary(uniqueKeysWithValues: map { item in
            (names.first { exact($0.0) == item.key }.map { exact($0.1) } ?? item.key, item.value)
        })
    }
}

/// The scenarios that also run on disk images.
@MainActor
private enum Scenario {
    static func caseChange(in base: URL, _ answer: Answer = .real) throws {
        for kinds in Kind.allCases.map({ [$0] }) + [Kind.allCases] {
            let f = Fixture(in: base), history = OperationHistory(), service = f.service(history, answer)
            let names = kinds.map { kinds.count == 1 ? ("foto", "Foto") : ("foto-\($0)", "Foto-\($0)") }
            for (kind, name) in zip(kinds, names) { f.make(kind, name.0) }
            // A panel can use a folder URL that ends with a slash.
            let sources = zip(kinds, names).map {
                URL(fileURLWithPath: f.path($1.0), isDirectory: $0 == .folder || $0 == .emptyFolder)
            }
            let before = try f.state(), batch = try service.preview(sources: sources, pattern: "^f", replacement: "F")
            let plan = kinds.count == 1 ? [service.previewSingle(source: sources[0], newName: "Foto")] : batch
            XCTAssertEqual([plan, batch].map { $0.map(\.status) }, Array(repeating: kinds.map { _ in .ready }, count: 2), "\(kinds)")
            guard plan.allSatisfy(\.isExecutable) else { continue }
            XCTAssertEqual(try service.apply(plan), kinds.count)
            XCTAssertEqual(try f.state(), before.renaming(names), "\(kinds) \(answer)")
            try history.undo()
            XCTAssertEqual(try f.state(), before, "\(kinds) \(answer)")
        }
    }

    /// FAT renames an item only by the form that created its name, and it never lists that form.
    static func unicode(in base: URL, _ answer: Answer = .real, precomposedCanFail: Bool = false) throws {
        let text = "\u{17E}lu\u{165}"
        for isPrecomposed in [true, false] {
            let name = isPrecomposed ? text.precomposedStringWithCanonicalMapping : text.decomposedStringWithCanonicalMapping
            for kind in [Kind.file, .emptyFile, .folder] {
                let f = Fixture(in: base), history = OperationHistory(), service = f.service(history, answer)
                f.make(kind, name)
                let before = try f.state()
                let plan = service.previewSingle(source: f.url(name), newName: "\u{17D}lu\u{165}")
                XCTAssertEqual(plan.status, .ready)
                let error = caught {
                    try service.apply([plan])
                    XCTAssertEqual(try f.state().keys.sorted(), [exact("\u{17D}lu\u{165}".decomposedStringWithCanonicalMapping)])
                    try history.undo()
                }
                if !isPrecomposed || !precomposedCanFail { XCTAssertNil(error, "\(exact(name)) \(answer)") }
                XCTAssertEqual(try f.state(), before, "\(kind) \(answer)")
                // exFAT and FAT may refuse to remove an item by another form of its name.
                for used in [name, "\u{17D}lu\u{165}"] {
                    for form in [used.precomposedStringWithCanonicalMapping, used.decomposedStringWithCanonicalMapping] {
                        _ = rename(f.path(form), f.path("removable"))
                    }
                }
            }
        }
    }

    static func swaps(in base: URL, _ answer: Answer = .real) throws {
        for names in [[("foto", "BAR"), ("bar", "Foto")], [("a", "B"), ("b", "C"), ("c", "A")]] {
            for kinds in [[Kind.file, .file, .file], [.folder, .emptyFile, .link]] {
                let f = Fixture(in: base), history = OperationHistory(), service = f.service(history, answer)
                for (kind, name) in zip(kinds, names) { f.make(kind, name.0) }
                let before = try f.state()
                XCTAssertEqual(try service.apply(f.plan(names)), names.count)
                XCTAssertEqual(try f.state(), before.renaming(names), "\(kinds) \(answer)")
                try history.undo()
                XCTAssertEqual(try f.state(), before, "\(kinds) \(answer)")
            }
        }
    }

    /// Fails in the middle of the new names, or in the snapshot when all items already have them.
    static func rollback(in base: URL, _ names: [(String, String)], _ answer: Answer = .real) throws {
        for failsInSnapshot in [false, true] {
            let f = Fixture(in: base), history = OperationHistory()
            for (kind, name) in zip([Kind.folder, .file, .emptyFile], names) { f.make(kind, name.0) }
            let before = try f.state()
            var placed = 0
            let service = f.service(history, answer, captureSnapshot: failsInSnapshot ? { _ in throw InjectedLinkError() } : nil) {
                placed += $1.isTemporary ? 0 : 1
                return placed == 2 && !$1.isTemporary && !failsInSnapshot ? EIO : $2()
            }
            let error = caught { try service.apply(f.plan(names)) }
            XCTAssertEqual(error is InjectedLinkError, failsInSnapshot, summary(error))
            if !failsInSnapshot {
                XCTAssertTrue(names.contains { "not moved \($0.0) 5" == summary(error) }, summary(error))
            }
            XCTAssertEqual(try f.state(), before, "\(names) \(answer), snapshot \(failsInSnapshot)")
            XCTAssertFalse(history.canUndo)
        }
    }

    /// Another app takes the name that `action` needs.
    static func foreign(in base: URL, _ kind: Kind, during action: Action, _ moment: Moment, _ answer: Answer = .real) throws {
        let f = Fixture(in: base), history = OperationHistory(), message = "\(kind) \(action) \(moment) \(answer)"
        f.make(.file, "foto")
        let own = try f.state()["foto"], name = action == .place ? "bar" : "foto"
        var isWaiting = action != .undo, other: String?
        func put() {
            isWaiting = false
            f.make(kind, name, "foreign")
            other = try? f.state()[name]
        }
        let service = f.service(history, answer, captureSnapshot: action == .rollback ? { _ in throw InjectedLinkError() } : nil) {
            guard isWaiting, $1.lastPathComponent == name else { return $2() }
            if moment == .beforeRename || moment == .afterStaging { put() }
            let code = $2()
            if moment == .afterRefusal { put() }
            return code
        }
        if moment == .afterStaging {
            f.make(.file, "bar")
            let staged = try f.state()["bar"]
            let error = caught { try service.apply(f.plan([("bar", "foto"), ("foto", "bar")])) }
            let after = try f.state()
            let temporary = try XCTUnwrap(after.keys.first { $0.hasPrefix(".mfm-rename-") && $0.hasSuffix("-bar") })
            XCTAssertEqual(summary(error), "not returned " + temporary, message)
            XCTAssertNotNil(other, message)
            XCTAssertEqual(after, ["foto": own, "bar": other, temporary: staged].compactMapValues { $0 }, message)
            XCTAssertFalse(history.canUndo)
            return
        }
        let plan = service.previewSingle(source: f.url("foto"), newName: "bar")
        if moment == .afterPreview { put() }
        if action == .undo {
            try service.apply([plan])
            isWaiting = true
        }
        let error = caught { if action == .undo { try history.undo() } else { try service.apply([plan]) } }
        XCTAssertEqual(summary(error), action == .rollback ? "not returned bar" : "exists " + name, message)
        XCTAssertNotNil(other, message)
        XCTAssertEqual(try f.state(), [action == .place ? "foto" : "bar": own, name: other].compactMapValues { $0 }, message)
        XCTAssertEqual(history.canUndo, action == .undo, message)
    }

    /// Another app replaces the item itself while only the letter case of its name changes.
    static func replacedItem(in base: URL, during action: Action, _ moment: Moment, _ answer: Answer = .real) throws {
        let f = Fixture(in: base), history = OperationHistory()
        let (name, newName) = action == .place ? ("foto", "Foto") : ("Foto", "foto")
        f.make(.file, "foto")
        let own = try f.state()["foto"]
        var isWaiting = action != .undo, other: String?
        func replace() {
            isWaiting = false
            f.move(name, to: "elsewhere")
            f.make(.file, name, "foreign")
            other = try? f.state()[name]
        }
        let service = f.service(history, answer, captureSnapshot: action == .rollback ? { _ in throw InjectedLinkError() } : nil) {
            guard isWaiting, $1.lastPathComponent == newName else { return $2() }
            if moment == .beforeRename { replace() }
            let code = $2()
            if moment == .afterRefusal { replace() }
            return code
        }
        if action == .undo { try service.apply(f.plan([("foto", "Foto")])); isWaiting = true }
        let error = caught { if action == .undo { try history.undo() } else { try service.apply(f.plan([("foto", "Foto")])) } }
        XCTAssertNotNil(error, "\(action) \(moment)")
        XCTAssertFalse(isWaiting, "\(action) \(moment): \(summary(error))")
        let after = try f.state()
        // An exclusive rename can change the letter case of the other item, but nothing else.
        let otherName = moment == .beforeRename ? after.keys.first { $0 != "elsewhere" } ?? "" : name
        XCTAssertEqual(after, ["elsewhere": own, otherName: other].compactMapValues { $0 }, "\(action) \(moment): \(summary(error))")
        XCTAssertEqual(after.count, 2)
    }

    static func conflict(_ f: Fixture, _ newNames: [String]) throws {
        let service = f.service(), before = try f.state()
        for newName in newNames {
            let batch = try service.preview(sources: [f.url("foto")], pattern: "^foto$", replacement: newName)
            XCTAssertEqual([service.previewSingle(source: f.url("foto"), newName: newName).status, batch[0].status],
                           [.conflict, .conflict], newName)
            XCTAssertThrowsError(try service.apply(batch))
            XCTAssertEqual(summary(caught { try service.apply(f.plan([("foto", newName)])) }), "exists " + newName)
            XCTAssertEqual(try f.state(), before, newName)
        }
    }

    static func hardLinks(in base: URL) throws {
        let f = Fixture(in: base), history = OperationHistory(), service = f.service(history)
        f.make(.file, "foto")
        XCTAssertEqual(link(f.path("foto"), f.path("bar")), 0)
        try conflict(f, ["bar", "BAR"])
        let before = try f.state(), plan = service.previewSingle(source: f.url("foto"), newName: "Foto")
        XCTAssertEqual(plan.status, .ready)
        try service.apply([plan])
        XCTAssertEqual(try f.state(), before.renaming([("foto", "Foto")]))
        try history.undo()
        XCTAssertEqual(try f.state(), before)
    }
}

@MainActor
final class CaseRenameTests: XCTestCase {
    func testChainRollbackAndLateCollision() throws {
        let chain = [("a", "b"), ("b", "c"), ("c", "d")]
        for answer in [Answer.real, .unsupported] {
            try Scenario.rollback(in: try base(), chain, answer)
            let f = Fixture(in: try base()), history = OperationHistory()
            for (name, _) in chain { f.make(.file, name) }
            var expected = try f.state().renaming([("c", "d")])
            let service = f.service(history, answer, hook: { _, target, rename in
                if target.lastPathComponent == "c" {
                    f.make(.file, "c", "foreign")
                    expected["c"] = try? f.state()["c"]
                }
                return rename()
            })
            XCTAssertEqual(summary(caught { try service.apply(f.plan(chain)) }), "not returned d")
            XCTAssertEqual(try f.state(), expected)
            XCTAssertFalse(history.canUndo)
        }
    }

    /// Another app takes an old name in the middle. Only the item that had it stays behind.
    func testBlockedRollbackReturnsEveryOtherItem() throws {
        let chain = (0..<5).map { (String($0), String($0 + 1)) }
        for plan in [chain, Array(chain.dropLast()) + [("4", "0")], [("0", "1"), ("1", "0")]] {
            for answer in [Answer.real, .unsupported] {
                let f = Fixture(in: try base()), history = OperationHistory()
                for (name, _) in plan { f.make(.file, name) }
                var expected = try f.state(), isWaiting = true
                let own = expected["1"]
                let service = f.service(history, answer, hook: { _, target, rename in
                    if isWaiting, target.lastPathComponent == "1" {
                        isWaiting = false
                        f.make(.file, "1", "foreign")
                        expected["1"] = try? f.state()["1"]
                    }
                    return rename()
                })
                let error = caught { try service.apply(f.plan(plan)) }
                let state = try f.state()
                let kept = try XCTUnwrap(state.keys.first { $0.hasPrefix(".mfm-rename-") && $0.hasSuffix("-1") }, summary(error))
                expected[kept] = own
                XCTAssertEqual(state, expected, "\(plan) \(answer)")
                XCTAssertEqual(summary(error), "not returned " + kept)
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    func testLongChain() throws {
        let f = Fixture(in: try base())
        let chain = (0..<3000).map { (String($0), String($0 + 1)) }
        for (name, _) in chain { f.make(.file, name) }
        let before = try f.state()
        var expected: [String: String] = [:]
        for (name, target) in chain { expected[target] = before[name] }
        XCTAssertEqual(try f.service().apply(f.plan(chain)), chain.count)
        XCTAssertEqual(try f.state(), expected)
    }

    func testTemporaryNameFitsLongNamesAndDeepFolders() throws {
        for deep in [false, true] {
            var root = try base()
            if deep {
                let length = Int(PATH_MAX) - 125
                while root.path.utf8.count + 1 < length {
                    let count = min(200, length - root.path.utf8.count - 1)
                    root.appendPathComponent(String(repeating: "d", count: count), isDirectory: true)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                }
            }
            let f = Fixture(in: root), history = OperationHistory()
            let emoji = "👩🏽‍🚀"
            let stem = String(repeating: "猫", count: deep ? 10 : 65)
            let tail = stem + emoji + String(repeating: "z", count: deep ? 2 : 254 - (stem + emoji).utf8.count)
            let a = "a" + tail, b = "b" + tail
            if !deep { XCTAssertEqual(a.utf8.count, 255) }
            f.make(.file, a)
            f.make(.file, b)
            let before = try f.state(), swap = [(a, b), (b, a)]
            var staged = 0
            let service = f.service(history, hook: { source, target, rename in
                if target.isTemporary {
                    staged += 1
                    XCTAssertLessThanOrEqual(target.path.utf8.count + 3, Int(PATH_MAX))
                    XCTAssertLessThanOrEqual(target.lastPathComponent.utf8.count, 253)
                    let suffix = String(target.lastPathComponent.dropFirst(49))
                    XCTAssertFalse(suffix.isEmpty)
                    XCTAssertTrue(source.lastPathComponent.hasPrefix(suffix))
                    XCTAssertEqual(suffix, "a" + stem)
                }
                return rename()
            })
            try service.apply(f.plan(swap))
            XCTAssertEqual(try f.state(), before.renaming(swap))
            try history.undo()
            XCTAssertEqual(staged, 2)
            XCTAssertEqual(try f.state(), before)
        }
    }

    private typealias Pair = (String, String)
    private var routes: [(plan: [Pair], forward: [Pair], undo: [Pair])] {
        let chain = [("a", "b"), ("b", "c")]
        let swap = [("a", "b"), ("b", "a")]
        let exchange = [("a", "~a"), ("b", "a"), ("~a", "b")]
        return [
            ([("a", "x")], [("a", "x")], [("x", "a")]),
            ([("a", "x"), ("b", "y")], [("a", "x"), ("b", "y")], [("y", "b"), ("x", "a")]),
            (chain, Array(chain.reversed()), [("b", "a"), ("c", "b")]),
            (Array(chain.reversed()), Array(chain.reversed()), [("b", "a"), ("c", "b")]),
            (swap, exchange, exchange),
            (chain + [("c", "a")], [("a", "~a"), ("c", "a"), ("b", "c"), ("~a", "b")],
             [("a", "~a"), ("b", "a"), ("c", "b"), ("~a", "c")]),
            ([("d", "e"), ("u", "u"), ("a", "b"), ("x", "y"), ("b", "a"), ("e", "f")],
             [("e", "f"), ("d", "e")] + exchange + [("x", "y")],
             [("e", "d"), ("f", "e")] + exchange + [("y", "x")])
        ]
    }

    func testExactRenameSteps() throws {
        for route in routes {
            let f = Fixture(in: try base()), history = OperationHistory()
            for (name, _) in route.plan { f.make(.file, name) }
            var steps: [String] = [], temporary: [URL: String] = [:]
            let service = f.service(history, hook: { source, target, rename in
                if target.isTemporary {
                    XCTAssertTrue(target.lastPathComponent.hasSuffix("-" + source.lastPathComponent), target.path)
                    temporary[target] = "~" + source.lastPathComponent
                }
                steps.append((temporary[source] ?? source.lastPathComponent) + "→" + (temporary[target] ?? target.lastPathComponent))
                return rename()
            })
            try service.apply(f.plan(route.plan))
            XCTAssertEqual(steps, route.forward.map { $0 + "→" + $1 })
            steps.removeAll()
            try history.undo()
            XCTAssertEqual(steps, route.undo.map { $0 + "→" + $1 })
        }
    }

    func testInterruptionAfterEachRenameStep() throws {
        for route in routes {
            for undo in [false, true] {
                let steps = undo ? route.undo : route.forward
                for limit in 0...steps.count {
                    let f = Fixture(in: try base()), history = OperationHistory()
                    for (name, _) in route.plan { f.make(.file, name) }
                    var remaining = undo ? Int.max : limit
                    let service = f.service(history, hook: { _, _, rename in
                        guard remaining > 0 else { return EIO }
                        remaining -= 1
                        return rename()
                    })
                    if undo { try service.apply(f.plan(route.plan)); remaining = limit }
                    var expected = try f.state()
                    let error = caught {
                        if undo { try history.undo() } else { try service.apply(f.plan(route.plan)) }
                    }
                    XCTAssertEqual(error == nil, limit == steps.count)
                    XCTAssertEqual(remaining, 0)
                    for (from, to) in steps.prefix(limit) { expected[to] = expected.removeValue(forKey: from) }
                    let actual = try f.state()
                    for key in expected.keys.filter({ $0.hasPrefix("~") }) {
                        let name = try XCTUnwrap(actual.keys.first {
                            $0.hasPrefix(".mfm-rename-") && $0.hasSuffix("-" + key.dropFirst())
                        })
                        expected[name] = expected.removeValue(forKey: key)
                    }
                    XCTAssertEqual(actual, expected, "\(route.plan), undo \(undo), step \(limit)")
                }
            }
        }
    }

    func testCaseChangeAndUndo() throws {
        for answer in Answer.allCases { try Scenario.caseChange(in: try base(), answer) }
    }

    func testCaseChangeOfNamesInBothUnicodeFormsAndUndo() throws {
        for answer in Answer.allCases { try Scenario.unicode(in: try base(), answer) }
        // These names differ in more than simple letter case.
        for (name, newName) in [("stra\u{DF}e", "STRASSE"), ("\u{3C3}", "\u{3A3}")] {
            let f = Fixture(in: try base()), history = OperationHistory(), service = f.service(history)
            f.make(.file, name)
            let before = try f.state()
            try service.apply([service.previewSingle(source: f.url(name), newName: newName)])
            XCTAssertEqual(try f.state(), before.renaming([(name, newName)]))
            try history.undo()
            XCTAssertEqual(try f.state(), before)
        }
    }

    func testSwapsAndCyclesThatChangeCaseAndUndo() throws {
        for answer in Answer.allCases { try Scenario.swaps(in: try base(), answer) }
    }

    func testChainThatChangesCaseInTwoFolders() throws {
        let base = try base(), history = OperationHistory(), folders = [Fixture(in: base), Fixture(in: base)]
        for f in folders { f.make(.file, "a"); f.make(.folder, "aa"); f.make(.file, "foto") }
        let before = try folders.map { try $0.state() }, service = folders[0].service(history)
        let sources = folders.flatMap { f in ["a", "aa"].map { f.url($0) } }
        let plan = try service.previewAffixes(sources: sources, prefix: "A", suffix: "")
            + service.preview(sources: folders.map { $0.url("foto") }, pattern: "^f", replacement: "F")
        XCTAssertEqual(plan.map(\.status), Array(repeating: .ready, count: 6))
        guard plan.allSatisfy(\.isExecutable) else { return }
        XCTAssertEqual(try service.apply(plan), 6)
        XCTAssertEqual(try folders.map { try $0.state() }, before.map { $0.renaming([("a", "Aa"), ("aa", "Aaa"), ("foto", "Foto")]) })
        try history.undo()
        XCTAssertEqual(try folders.map { try $0.state() }, before)
    }

    func testFailedCycleReturnsEveryItem() throws {
        for answer in [Answer.real, .unsupported] {
            try Scenario.rollback(in: try base(), [("a", "b"), ("b", "c"), ("c", "a")], answer)
        }
    }

    func testFailedCaseChangeReturnsEveryItem() throws {
        for names in [[("a", "B"), ("b", "C"), ("c", "A")], [("foto", "Foto"), ("a", "B"), ("b", "A")]] {
            for answer in Answer.allCases { try Scenario.rollback(in: try base(), names, answer) }
        }
    }

    func testTwoItemsThatWouldHaveTheSameName() throws {
        let f = Fixture(in: try base()), history = OperationHistory()
        for name in ["a", "b"] { f.make(.file, name) }
        let before = try f.state()
        XCTAssertNotNil(caught { try f.service(history).apply(f.plan([("a", "Foto"), ("b", "foto")])) })
        XCTAssertEqual(try f.state(), before)
        XCTAssertFalse(history.canUndo)
    }

    func testNameOfAnItemThatStaysIsAConflict() throws {
        let f = Fixture(in: try base()), service = f.service()
        for name in ["foto", "bar"] { f.make(.file, name) }
        try Scenario.conflict(f, ["bar", "BAR"])
        let before = try f.state()
        XCTAssertEqual(try service.preview(sources: [f.url("foto"), f.url("bar")], pattern: "^foto$", replacement: "Bar").map(\.status),
                       [.conflict, .unchanged])
        // An item with an invalid new name stays too.
        XCTAssertEqual(try service.preview(sources: [f.url("xbar"), f.url("bar")], pattern: "^(?:x(.*)|.*)$", replacement: "$1")
            .map(\.status), [.conflict, .invalid])
        let forged = [f.plan([("foto", "bar"), ("bar", "Bar")]),
                      f.plan([("foto", "bar")]) + [RenamePlanItem(original: f.url("bar"), candidate: f.url("x"), status: .unchanged)],
                      f.plan([("foto", "x"), ("FOTO", "y")]), f.plan([("foto", "../foto")])]
        for plan in forged {
            XCTAssertNotNil(caught { try service.apply(plan) }, "\(plan)")
            XCTAssertEqual(try f.state(), before, "\(plan)")
        }
    }

    func testCaseChangeInAFolderThatCannotBeListedIsAConflict() throws {
        let f = Fixture(in: try base())
        f.make(.file, "foto")
        let before = try f.state()
        XCTAssertEqual(chmod(f.folder.path, 0o300), 0)
        XCTAssertEqual(f.service().previewSingle(source: f.url("foto"), newName: "Foto").status, .conflict)
        XCTAssertNotNil(caught { try f.service().apply(f.plan([("foto", "Foto")])) })
        XCTAssertEqual(chmod(f.folder.path, 0o700), 0)
        XCTAssertEqual(try f.state(), before)
    }

    func testHardLinks() throws { try Scenario.hardLinks(in: try base()) }

    func testForeignItemIsNeverReplacedByANewName() throws {
        for kind in [Kind.file, .link, .emptyFolder] {
            for (moment, answer) in foreignMoments + [(.afterPreview, .real), (.afterStaging, .real), (.afterStaging, .unsupported)] {
                try Scenario.foreign(in: try base(), kind, during: .place, moment, answer)
            }
        }
    }

    func testForeignItemIsNeverReplacedByTheRollbackOrUndo() throws {
        for kind in [Kind.file, .link, .emptyFolder] {
            for (moment, answer) in foreignMoments {
                try Scenario.foreign(in: try base(), kind, during: .rollback, moment, answer)
                try Scenario.foreign(in: try base(), kind, during: .undo, moment, answer)
            }
        }
    }

    private var foreignMoments: [(Moment, Answer)] {
        [(.beforeRename, .real), (.beforeRename, .unsupported), (.afterRefusal, .unsupported)]
    }

    func testReplacedItemKeepsItsContentsWhenOnlyTheCaseChanges() throws {
        for action in Action.allCases {
            try Scenario.replacedItem(in: try base(), during: action, .afterRefusal, .unsupported)
            try Scenario.replacedItem(in: try base(), during: action, .beforeRename, .real)
        }
    }

    func testOtherErrorsDoNotStartTheFallback() throws {
        for code in [EPERM, EINVAL, EOPNOTSUPP, ENOSYS, EXDEV] {
            for newName in ["bar", "Foto"] {
                let f = Fixture(in: try base())
                f.make(.file, "foto")
                let before = try f.state()
                let error = caught { try f.service(hook: { _, _, _ in code }).apply(f.plan([("foto", newName)])) }
                XCTAssertEqual(summary(error), "not moved foto \(code)", newName)
                XCTAssertEqual(try f.state(), before)
            }
        }
    }

    func testEveryItemThatWasNotReturnedIsReported() throws {
        let names = [("a", "x"), ("b", "y"), ("c", "z")]
        // Two old names are occupied, so those items keep their new names.
        let f = Fixture(in: try base())
        for name in names { f.make(.file, name.0) }
        let before = try f.state()
        let error = caught {
            try f.service(captureSnapshot: { _ in
                for name in ["a", "b"] { f.make(.link, name) }
                throw InjectedLinkError()
            }).apply(f.plan(names))
        }
        XCTAssertEqual(summary(error), "not returned x, y")
        XCTAssertEqual(try f.state().filter { !$0.value.contains(" link ") }, before.renaming(Array(names.prefix(2))))
        XCTAssertEqual(try f.state().count, 5)

        // A cycle stops with one temporary name and two new names. No return move works.
        let failing = Fixture(in: try base())
        for name in names { failing.make(.file, name.0) }
        let values = try failing.state().values.sorted()
        var moves = 0
        let failure = caught {
            try failing.service(hook: { _, _, rename in
                moves += 1
                return moves <= 3 ? rename() : EIO
            }).apply(failing.plan([("a", "b"), ("b", "c"), ("c", "a")]))
        }
        let paths = (failure as? LocalCopyExecutionFailure)?.affectedPaths ?? []
        XCTAssertEqual(paths.map(\.lastPathComponent).sorted(), try failing.state().keys.sorted(), summary(failure))
        XCTAssertEqual(paths.filter(\.isTemporary).count, 1)
        XCTAssertEqual(paths.dropFirst().map(\.lastPathComponent), ["c", "a"])
        XCTAssertEqual(try failing.state().values.sorted(), values)

        // Both names are occupied, so the item keeps its temporary name.
        try Scenario.foreign(in: try base(), .link, during: .place, .afterStaging)
    }

    func testItemThatCannotBeFoundIsReported() throws {
        func run(_ names: [(String, String)],
                 hook: @escaping (Fixture, URL, URL, () -> Int32) -> Int32) throws -> (Fixture, String) {
            let f = Fixture(in: try base())
            for name in names { f.make(.file, name.0) }
            return (f, summary(caught { try f.service(hook: { hook(f, $0, $1, $2) }).apply(f.plan(names)) }))
        }
        let single = [("foto", "bar")], swap = [("foto", "bar"), ("bar", "foto")]
        for plan in [single, swap] {
            // Another app replaces the item just before it moves. Do not move the replacement again.
            var calls = 0
            let (f, error) = try run(plan) { f, _, _, rename in
                calls += 1
                f.move("foto", to: "elsewhere")
                f.make(.file, "foto", "foreign")
                return rename()
            }
            let moved = try XCTUnwrap(try f.state().first { $0.value.hasSuffix(" foreign") })
            XCTAssertEqual(error, "not returned " + moved.key)
            XCTAssertEqual(try f.state().keys.sorted(), ([moved.key, "elsewhere"] + plan.dropFirst().map { $0.0 }).sorted())
            XCTAssertEqual(calls, 1)

            // The call failed and the item is at neither path.
            var destination = ""
            let (_, missing) = try run(plan) { f, _, target, _ in
                destination = target.lastPathComponent
                f.move("foto", to: "elsewhere")
                return EIO
            }
            XCTAssertEqual(missing, "not returned foto, " + destination)

            // Fail after moving to the temporary name, from it, or directly to the new name.
            for failureStep in plan.count == 1 ? [1] : [1, 3] {
                var step = 0
                let (returned, failure) = try run(plan) { _, _, _, rename in
                    step += 1
                    let code = rename()
                    return step == failureStep ? EIO : code
                }
                XCTAssertEqual(failure, "not moved foto 5")
                XCTAssertEqual(try returned.state().keys.sorted(), plan.map { $0.0 }.sorted())
                for (name, value) in try returned.state() { XCTAssertTrue(value.hasSuffix("contents of " + name)) }
            }
        }

        // An item disappears before it moves, or while it has its temporary name.
        for isStaged in [false, true] {
            var calls = 0, temporary = ""
            let (f, error) = try run(isStaged ? [("a", "b"), ("b", "a")] : [("a", "x"), ("b", "y")]) { f, _, target, rename in
                calls += 1
                let code = rename()
                if calls == 1 { temporary = target.lastPathComponent }
                if calls == (isStaged ? 2 : 1) { f.move(isStaged ? temporary : "b", to: "elsewhere") }
                return code
            }
            XCTAssertEqual(error, isStaged ? "not returned " + temporary : "missing b")
            XCTAssertEqual(try f.state().keys.sorted(), [isStaged ? "b" : "a", "elsewhere"])
        }
    }

    /// Both spellings of a name lead to the item, so its identity does not show which one it has.
    func testCaseChangeThatFailsAfterItMovedTheItem() throws {
        for action in Action.allCases {
            for failsOnce in [true, false] {
                let f = Fixture(in: try base()), history = OperationHistory(), message = "\(action), once: \(failsOnce)"
                f.make(.file, "foto")
                let before = try f.state()
                var isFailing = action != .undo
                let service = f.service(history, captureSnapshot: action == .rollback ? { _ in throw InjectedLinkError() } : nil) {
                    let code = $2()
                    guard isFailing, action != .rollback || $1.lastPathComponent == "foto" else { return code }
                    isFailing = !failsOnce
                    return EIO
                }
                if action == .undo { try service.apply(f.plan([("foto", "Foto")])); isFailing = true }
                let renamed = try f.state()
                let error = caught { if action == .undo { try history.undo() } else { try service.apply(f.plan([("foto", "Foto")])) } }
                XCTAssertEqual(error is InjectedLinkError, action == .rollback, summary(error))
                if action != .rollback {
                    XCTAssertEqual(summary(error), action == .undo ? "not moved Foto 5" : "not moved foto 5", message)
                }
                XCTAssertEqual(try f.state(), action == .undo ? renamed : before, message)
                isFailing = false
                if action == .undo { try history.undo() }
                XCTAssertEqual(try f.state(), before, message)
            }
        }
    }

    func testSnapshotOfAnotherItemFailsTheRename() throws {
        let f = Fixture(in: try base()), history = OperationHistory()
        for name in ["foto", "other"] { f.make(.file, name) }
        let before = try f.state()
        let service = f.service(history, captureSnapshot: { _ in try FileTreeSnapshot.capture(at: f.url("other")) })
        XCTAssertEqual(summary(caught { try service.apply(f.plan([("foto", "bar")])) }), "changed bar")
        XCTAssertEqual(try f.state(), before)
        XCTAssertFalse(history.canUndo)
    }

    /// The app keeps the Undo record only if the action did not start any progress.
    func testFailedUndoReturnsEveryItemAndKeepsItsRecord() async throws {
        for names in [[("a", "b"), ("b", "c"), ("c", "a")], [("foto", "Foto"), ("a", "B"), ("b", "A")]] {
            let f = Fixture(in: try base()), history = OperationHistory()
            for name in names { f.make(.file, name.0) }
            let before = try f.state()
            var placed = -100
            let service = f.service(history, hook: {
                placed += $1.isTemporary ? 0 : 1
                return placed == 2 && !$1.isTemporary ? EIO : $2()
            })
            try service.apply(f.plan(names))
            let renamed = try f.state()
            placed = 0
            let item = try history.takeUndo()
            let progress = UndoProgress(paths: item.paths, total: item.total, publish: { _, _ in })
            let error = await Task.detached { caught { try item.action(progress) } }.value
            XCTAssertTrue(names.contains { "not moved \($0.1) 5" == summary(error) }, summary(error))
            XCTAssertEqual(try f.state(), renamed, "\(names)")
            XCTAssertTrue(progress.completed.isEmpty && progress.attempted == nil && !progress.legacyStarted)
            history.restoreUndo(item)
            try history.undo()
            XCTAssertEqual(try f.state(), before)
        }
    }

    func testOldNameKeepsItsExactBytes() throws {
        let name = "\u{17E}lu\u{165}".precomposedStringWithCanonicalMapping, other = name.decomposedStringWithCanonicalMapping
        // The last source has another letter case than the stored name.
        for (stored, used, unchanged) in [(name, name, other), (name, other, name), ("foto", "FOTO", "foto")] {
            for fails in [false, true] {
                let f = Fixture(in: try base()), history = OperationHistory(), source = f.url(used)
                f.make(.file, stored)
                let before = try f.state()
                XCTAssertEqual(before.keys.sorted(), [exact(stored)])
                let service = f.service(history, captureSnapshot: fails ? { _ in throw InjectedLinkError() } : nil)
                let batch = try service.preview(sources: [source], pattern: "^.*$", replacement: unchanged)
                XCTAssertEqual([service.previewSingle(source: source, newName: unchanged).status] + batch.map(\.status),
                               [.unchanged, .unchanged], "\(exact(stored)) from \(exact(used))")
                XCTAssertNotNil(caught { try service.apply([RenamePlanItem(original: source, candidate: f.url(unchanged), status: .ready)]) })
                XCTAssertEqual(try f.state(), before)
                let error = caught { try service.apply([service.previewSingle(source: source, newName: "bar")]) }
                XCTAssertEqual(error is InjectedLinkError, fails, summary(error))
                if !fails {
                    XCTAssertEqual(try f.state().keys.sorted(), ["bar"])
                    try history.undo()
                }
                XCTAssertEqual(try f.state(), before, "\(exact(stored)) from \(exact(used)), failure \(fails)")
            }
        }
    }

    func testReportedPathKeepsItsExactBytes() throws {
        let name = "\u{17E}lu\u{165}".precomposedStringWithCanonicalMapping
        // A volume that refuses an own spelling forces the same Undo through a temporary name.
        for staged in [false, true] {
            let f = Fixture(in: try base()), history = OperationHistory()
            f.make(.file, name)
            let before = try f.state()
            var isFailing = false, hasMoved = false
            let service = f.service(history, hook: { source, target, rename in
                guard isFailing else { return rename() }
                if !hasMoved {
                    if staged && target.isTemporary { return rename() }
                    if staged && !source.isTemporary { return EEXIST }
                    XCTAssertEqual(source.isTemporary, staged)
                    XCTAssertEqual(rename(), 0)
                    hasMoved = true
                }
                return EIO
            })
            try service.apply([service.previewSingle(source: f.url(name), newName: staged ? name.uppercased() : "bar")])
            isFailing = true
            guard case FileManagerError.rollbackFailed(let url)? = caught({ try history.undo() }) else { return XCTFail("No path") }
            XCTAssertEqual(try f.state(), before)
            XCTAssertEqual([exact(url.lastPathComponent)], try listedNames(atPath: f.folder.path).map(exact))
        }
    }

    /// Only with the fallback, where the volume could overwrite the ordinary file.
    func testOrdinaryAttributeFileIsKept() throws {
        for (newName, error) in [("bar", "exists ._bar"), ("Foto", "no error")] {
            let f = Fixture(in: try base())
            for name in ["foto", "._" + newName] { f.make(.file, name) }
            let before = try f.state()
            XCTAssertEqual(summary(caught { try f.service(nil, .unsupported).apply(f.plan([("foto", newName)])) }), error)
            XCTAssertEqual(try f.state(), newName == "bar" ? before : before.renaming([("foto", "Foto")]))
        }
    }

    private func base() throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RCRename-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        addTeardownBlock { removeFixture(base) }
        XCTAssertEqual(pathconf(base.path, _PC_CASE_SENSITIVE), 0, "These tests need a volume that ignores letter case")
        return base
    }
}

@MainActor
final class DiskImageRenameTests: DiskImageTestCase {
    private let fat = ["exfat", "fat32"]
    private var all: [String] { ["apfs", "case", "hfs"] + fat }

    private func onVolumes(_ names: [String], _ body: (_ volume: String, _ base: URL) throws -> Void) throws {
        for name in names {
            let mount = try mountPoint(name), base = mount.appendingPathComponent("RCCopyFailure")
            try resetVolume(mount)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let error = caught { try body(name, base) }
            XCTAssertNil(error, "\(name): \(summary(error))")
            try resetVolume(mount)
        }
    }

    func testCaseChangeAndUndoOnEveryVolume() throws {
        try onVolumes(all) { try Scenario.caseChange(in: $1) }
    }

    func testCaseChangeOfNamesInBothUnicodeFormsOnEveryVolume() throws {
        try onVolumes(all) { try Scenario.unicode(in: $1, precomposedCanFail: $0 == "fat32") }
    }

    func testSwapsAndCyclesOnEveryVolume() throws {
        try onVolumes(all) { _, base in
            try Scenario.swaps(in: base)
            for names in [[("a", "B"), ("b", "C"), ("c", "A")], [("foto", "Foto"), ("a", "B"), ("b", "A")]] {
                try Scenario.rollback(in: base, names)
            }
        }
    }

    func testForeignItemIsNeverReplacedOnEveryVolume() throws {
        try onVolumes(all) { volume, base in
            for action in Action.allCases {
                try Scenario.foreign(in: base, .file, during: action, .beforeRename)
                guard self.fat.contains(volume) else { continue }
                try Scenario.foreign(in: base, .file, during: action, .afterRefusal)
                try Scenario.replacedItem(in: base, during: action, .afterRefusal)
            }
        }
    }

    func testOtherItemsAndHardLinksAreConflicts() throws {
        try onVolumes(["hfs"]) { try Scenario.hardLinks(in: $1) }
        try onVolumes(["case"]) { _, base in
            for isLink in [false, true] {
                let f = Fixture(in: base)
                f.make(.file, "foto")
                if isLink { XCTAssertEqual(link(f.path("foto"), f.path("Foto")), 0) } else { f.make(.file, "Foto") }
                try Scenario.conflict(f, ["Foto"])
                XCTAssertEqual(try f.state().count, 2)
            }
        }
    }
}
