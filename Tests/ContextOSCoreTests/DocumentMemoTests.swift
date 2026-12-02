import Foundation
import Testing
@testable import ContextOSCore

/// One query slices and resolves the same document many times, so a prepared
/// document remembers what follows from its text alone. These tests pin that a
/// document that has already answered gives the same answers as a fresh one.
@Suite("Per-document memo")
struct DocumentMemoTests {

    private struct Request {
        var terms: [String]
        var names: Set<String>
        var compact: Bool
        var helpers: Bool
        var requireAll: Bool
    }

    private static let swiftSource: String = """
    import Foundation

    let defaultLimit = 3
    var sharedCounter = 0

    struct Session {
        let token: String
        var attempts = 0

        func isValid(now: Int) -> Bool {
            return validate(token, limit: defaultLimit) && attempts < defaultLimit
        }

        mutating func retry() {
            attempts += 1
            sharedCounter += 1
        }
    }

    final class LoginService {
        private let store: SessionStore
        var last: Session?

        init(store: SessionStore) {
            self.store = store
        }

        func login(name: String) -> Session {
            let session = Session(token: makeToken(name))
            store.save(session)
            last = session
            return session
        }

        func logout() {
            last = nil
        }
    }

    func validate(_ token: String, limit: Int) -> Bool {
        return !token.isEmpty && token.count < limit * 100
    }

    func makeToken(_ name: String) -> String {
        let prefix = "t-"
        return prefix + name
    }

    func unrelated() -> Int {
        return 1
    }
    """

    // `budget` names the keyword arguments of the multi-line `settings` value.
    // Whether those lines count as bindings differs between the first and the
    // second binding pass, so slicing `budget` tells the two remembered passes apart.
    private static let pythonSource: String = """
    import os
    from helpers import verify

    LIMIT = 3
    settings = dict(
        retries = 2,
        timeout = 10,
    )

    class Account:
        weight: int = 1

        def value(self):
            return compute(self.weight, LIMIT)

        def reset(self):
            self.weight = 0

    def compute(weight, limit):
        return verify(weight) * limit

    def budget():
        return retries + timeout

    def unused():
        return os.getcwd()
    """

    private static let typeScriptSource: String = """
    import { verify } from './helpers';

    const LIMIT = 3;
    export const table = {
      first: 1,
      second: 2,
    };

    export function login(value: string): boolean {
      return verify(value) && check(value, LIMIT);
    }

    function check(value: string, limit: number): boolean {
      return value.length < limit * 100;
    }

    export class Session {
      token: string = '';
      isValid(): boolean { return check(this.token, LIMIT); }
    }
    """

    private static func requests(for names: [Set<String>]) -> [Request] {
        var requests: [Request] = []
        for exact in names {
            for compact in [false, true] {
                for helpers in [true, false] {
                    for requireAll in [false, true] {
                        requests.append(Request(terms: [], names: exact, compact: compact, helpers: helpers, requireAll: requireAll))
                    }
                }
            }
        }
        requests.append(Request(terms: ["login"], names: [], compact: false, helpers: true, requireAll: false))
        requests.append(Request(terms: ["session", "valid"], names: [], compact: true, helpers: true, requireAll: false))
        requests.append(Request(terms: ["limit"], names: [], compact: false, helpers: false, requireAll: false))
        return requests
    }

    private func expectSameSlices(source: String, language: Language, names: [Set<String>]) {
        // Low thresholds so short fixtures are really sliced.
        let slicer = CodeSlicer(minLinesToSlice: 5, maxKeepFraction: 0.95)
        let shared = slicer.prepare(source: source, language: language)
        let requests: [Request] = Self.requests(for: names)
        // Forwards then backwards: every request meets both an empty and a
        // filled memo, and the second binding pass is reached in both orders.
        let order: [Request] = requests + Array(requests.reversed())
        for (index, request) in order.enumerated() {
            let fresh = slicer.prepare(source: source, language: language)
            let reused = slicer.slice(shared, terms: request.terms, exactNames: request.names, compact: request.compact,
                                      collectReferences: true, includeLocalHelpers: request.helpers,
                                      requireAllNames: request.requireAll)
            let expected = slicer.slice(fresh, terms: request.terms, exactNames: request.names, compact: request.compact,
                                        collectReferences: true, includeLocalHelpers: request.helpers,
                                        requireAllNames: request.requireAll)
            #expect(reused.content == expected.content, "request \(index) \(request)")
            #expect(reused.sliced == expected.sliced)
            #expect(reused.keptLines == expected.keptLines)
            #expect(reused.totalLines == expected.totalLines)
            #expect(reused.dependencyCode == expected.dependencyCode, "request \(index) \(request)")
            #expect(reused.omittedLocalNames == expected.omittedLocalNames)
            if index % 5 == 0 {
                #expect(slicer.implementationNames(shared) == slicer.implementationNames(fresh))
            }
        }
        #expect(slicer.implementationNames(shared) == slicer.implementationNames(slicer.prepare(source: source, language: language)))
    }

    @Test("remembered binding passes equal running the passes directly")
    func bindingPassesMatchDirectRuns() {
        let slicer = CodeSlicer()
        let fixtures: [(source: String, language: Language)] = [
            (Self.swiftSource, .swift), (Self.pythonSource, .python), (Self.typeScriptSource, .typescript)
        ]
        for fixture in fixtures {
            let reference = slicer.prepare(source: fixture.source, language: fixture.language)
            var once: [Symbol] = reference.parsed.symbols
            slicer.addBindings(to: &once, lexicon: reference.lexicon, language: reference.language)
            var twice: [Symbol] = once
            slicer.addBindings(to: &twice, lexicon: reference.lexicon, language: reference.language)

            // Second pass asked first, then the first, then both again.
            let later = slicer.prepare(source: fixture.source, language: fixture.language)
            #expect(slicer.symbols(of: later, bindingPasses: 2) == twice)
            #expect(slicer.symbols(of: later, bindingPasses: 1) == once)
            #expect(slicer.symbols(of: later, bindingPasses: 2) == twice)
            #expect(slicer.symbols(of: later, bindingPasses: 0) == later.parsed.symbols)

            let earlier = slicer.prepare(source: fixture.source, language: fixture.language)
            #expect(slicer.symbols(of: earlier, bindingPasses: 1) == once)
            #expect(slicer.symbols(of: earlier, bindingPasses: 1) == once)
            #expect(slicer.symbols(of: earlier, bindingPasses: 2) == twice)
            #expect(once.count > reference.parsed.symbols.count)
            if fixture.language == .python {
                // This fixture is what tells the passes apart; see `pythonSource`.
                #expect(twice.count > once.count)
            }
        }
    }

    @Test("a document sliced before slices the same as a fresh one")
    func slicesAreUnaffectedByEarlierSlices() {
        let swiftNames: [Set<String>] = [["login"], ["session.isvalid"], ["validate", "maketoken"], ["defaultlimit"],
                                         ["loginservice"], ["sharedcounter", "retry"], ["missing"]]
        expectSameSlices(source: Self.swiftSource, language: .swift, names: swiftNames)
        let pythonNames: [Set<String>] = [["account.value"], ["compute"], ["limit"], ["settings"], ["retries"], ["account"], ["budget"]]
        expectSameSlices(source: Self.pythonSource, language: .python, names: pythonNames)
        let typeScriptNames: [Set<String>] = [["login"], ["check"], ["table"], ["session.isvalid"], ["limit", "first"]]
        expectSameSlices(source: Self.typeScriptSource, language: .typescript, names: typeScriptNames)
    }

    @Test("a real slice is produced, so the comparison above is not between whole files")
    func fixturesAreSliced() {
        let slicer = CodeSlicer(minLinesToSlice: 5, maxKeepFraction: 0.95)
        let document = slicer.prepare(source: Self.swiftSource, language: .swift)
        let result = slicer.slice(document, terms: [], exactNames: ["login"], collectReferences: true)
        #expect(result.sliced)
        #expect(result.content.contains("func login"))
        #expect(result.content.contains("func makeToken"))
        #expect(!result.content.contains("return 1"))
        #expect(slicer.implementationNames(document).contains("defaultLimit"))
        #expect(slicer.implementationNames(document).contains("LoginService.login"))
    }

    @Test("a document resolved before resolves the same as a fresh one")
    func resolutionsAreUnaffectedByEarlierResolutions() throws {
        let store = try IndexStore(path: ":memory:")
        var files: [String: IndexedFile] = [:]
        func add(_ path: String, _ symbols: [Symbol]) throws {
            let file = IndexedFile(relativePath: path, language: .swift, byteSize: 10, lineCount: 10, contentHash: path, modifiedAt: 0)
            let id = try store.insertFile(file)
            for symbol in symbols { try store.insertSymbol(symbol, fileID: id) }
            files[path] = file
        }
        try add("Package.swift", [])
        try add("Sources/App/Login.swift", [Symbol(name: "LoginService", kind: .type, line: 20, endLine: 38),
                                             Symbol(name: "validate", kind: .function, line: 40, endLine: 42)])
        try add("Sources/App/Store.swift", [Symbol(name: "SessionStore", kind: .type, line: 1, endLine: 9),
                                             Symbol(name: "save", kind: .method, line: 3, endLine: 5)])
        try add("Sources/App/Tokens.swift", [Symbol(name: "externalToken", kind: .function, line: 1, endLine: 4),
                                              Symbol(name: "Audit", kind: .type, line: 6, endLine: 9)])
        let available: [String: Set<String>] = [
            "Sources/App/Store.swift": ["SessionStore", "SessionStore.save", "SessionStore.init"],
            "Sources/App/Tokens.swift": ["externalToken", "Audit", "Audit.init", "Audit.record"]
        ]
        let slicer = CodeSlicer(minLinesToSlice: 5, maxKeepFraction: 0.95)
        let path: String = "Sources/App/Login.swift"
        let shared = slicer.prepare(source: Self.swiftSource, language: .swift)
        let whole: String = shared.lexicon.codeLines.joined(separator: "\n")
        let codes: [String] = [
            whole,
            "func login(name: String) -> Session {\n    let session = Session(token: makeToken(name))\n    store.save(session)\n    return session\n}",
            "private let store: SessionStore\ninit(store: SessionStore) {\n    self.store = store\n}",
            "let session = Session(token: externalToken(name))\nlet other: SessionStore = SessionStore()\nother.save(session)",
            "func note(audit: Audit, store: SessionStore) {\n    audit.record(externalToken(\"a\"))\n    store.save(last)\n}"
        ]
        let requested: [Set<String>] = [[], ["login"], ["LoginService.login", "validate"]]
        var asked = 0
        for round in 0..<2 {
            for code in (round == 0 ? codes : Array(codes.reversed())) {
                for names in requested {
                    let resolver = SourceDependencyResolver(files: files, store: store, wantsTests: false)
                    let fresh = slicer.prepare(source: Self.swiftSource, language: .swift)
                    let reused = try resolver.resolve(path: path, document: shared, code: code, requested: names) { available[$0] ?? [] }
                    let expected = try resolver.resolve(path: path, document: fresh, code: code, requested: names) { available[$0] ?? [] }
                    #expect(reused.files == expected.files, "code \(code.prefix(30)) names \(names)")
                    #expect(reused.issues == expected.issues)
                    asked += 1
                }
            }
        }
        #expect(asked == 30)
        // The fixture really resolves something, so equality is not vacuous.
        let resolver = SourceDependencyResolver(files: files, store: store, wantsTests: false)
        let found = try resolver.resolve(path: path, document: shared, code: codes[4], requested: []) { available[$0] ?? [] }
        #expect(found.files["Sources/App/Tokens.swift"]?.contains("externalToken") == true)
        #expect(found.files["Sources/App/Tokens.swift"]?.contains("Audit.record") == true)
        #expect(found.files["Sources/App/Store.swift"]?.contains("SessionStore.save") == true)
    }
}
