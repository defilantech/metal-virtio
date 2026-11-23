import Foundation
import Metal
import XCTest

@testable import mvgpu_host

/// A compile error goes back to the guest. Metal's diagnostics quote every file a source #includes, so a
/// guest could read host files the compiler service can reach; only the guest's own source
/// (program_source) may appear. A blob must belong to a context that exists.
final class DiagnosticsTests: XCTestCase {
    func testDiagnosticsKeepOnlyTheGuestsOwnSource() {
        let raw = """
            Compilation failed:\u{20}

            program_source:1:10: error: expected ';'
            int x = 1
                     ^
            In file included from program_source:2:
            /usr/share/dict/words:1:1: error: unknown type name 'A'
            A
            ^
            program_source:3:1: warning: unused
            """
        let s = MetalExecutor.guestSafeDiagnostics(raw)
        XCTAssertTrue(s.contains("program_source:1:10: error: expected ';'"))
        XCTAssertTrue(s.contains("program_source:3:1: warning: unused"))
        XCTAssertFalse(s.contains("/usr/share/dict/words"), s)
        XCTAssertFalse(s.contains("unknown type name 'A'"), s)
    }

    func testAnIncludedHostFileDoesNotReachTheGuest() throws {
        guard FileManager.default.fileExists(atPath: "/usr/share/dict/words") else { throw XCTSkip("no /usr/share/dict/words") }
        let dev = MTLCreateSystemDefaultDevice()!
        var text = ""
        do { _ = try dev.makeLibrary(source: "#include \"/usr/share/dict/words\"\n", options: nil) } catch { text = "\(error)" }
        XCTAssertTrue(text.contains("/usr/share/dict/words"), "the raw diagnostics quote the file (precondition)")
        XCTAssertFalse(MetalExecutor.guestSafeDiagnostics(text).contains("/usr/share/dict/words"))
    }

    func testBlobForAContextThatDoesNotExistIsRefused() throws {
        let e = try MetalExecutor()
        XCTAssertThrowsError(try e.createResource(id: 1, size: e.pageSize, owner: 99))
        try e.createContext(id: 99, capset: MV.capsetID, name: "now it exists")
        XCTAssertNoThrow(try e.createResource(id: 1, size: e.pageSize, owner: 99))
    }
}
