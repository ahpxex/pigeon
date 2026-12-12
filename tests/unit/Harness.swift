import Foundation

/// A minimal test runner: no XCTest, so the tests build with plain
/// swiftc against the app's own source files.
final class Harness {
    private(set) var failures = 0
    private(set) var passes = 0
    private var current = ""

    func test(_ name: String, _ body: () throws -> Void) {
        current = name
        let before = failures
        do {
            try body()
        } catch {
            fail("threw \(error)")
        }
        if failures == before {
            passes += 1
            print("PASS  \(name)")
        }
    }

    func check(_ condition: Bool, _ message: @autoclosure () -> String,
               line: Int = #line) {
        if !condition { fail("\(message()) (line \(line))") }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ what: String = "value",
                             line: Int = #line) {
        if actual != expected {
            fail("\(what): expected \(String(reflecting: expected)), got \(String(reflecting: actual)) (line \(line))")
        }
    }

    func throwsError(_ what: String, line: Int = #line, _ body: () throws -> Void) -> Error? {
        do {
            try body()
            fail("\(what): expected an error (line \(line))")
            return nil
        } catch {
            return error
        }
    }

    private func fail(_ message: String) {
        failures += 1
        print("FAIL  \(current): \(message)")
    }
}

/// A scratch home directory, removed when the test finishes.
final class ScratchHome {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pigeon-unit-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ relative: String) -> URL { url.appendingPathComponent(relative) }

    func write(_ relative: String, _ text: String, mode: Int? = nil) throws {
        let file = path(relative)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        if let mode {
            try FileManager.default.setAttributes(
                [.posixPermissions: mode], ofItemAtPath: file.path)
        }
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOf: path(relative), encoding: .utf8)
    }

    func json(_ relative: String) -> [String: Any]? {
        (try? Data(contentsOf: path(relative)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    }

    func mode(_ relative: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path(relative).path))?[.posixPermissions] as? Int
    }

    func isSymlink(_ relative: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path(relative).path))?[.type]
            as? FileAttributeType == .typeSymbolicLink
    }
}
