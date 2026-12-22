import Foundation
import XCTest

@testable import mvgpu_host

/// Tests for Phase 1 security hardening in MsgExec:
/// 1. Per-table MTL4ArgumentTable bind-count bounds checking (descriptor counts < per-function max).
/// 2. Scrubbing host/SDK paths from metal-cpp shader compile NSErrors.
final class SecurityHardeningTests: XCTestCase {
    /// An MTL4ArgumentTable created with maxBufferBindCount = 2 must accept indices 0 and 1
    /// and refuse index 2 (even though Metal's per-function buffer limit is 31).
    func testMTL4ArgumentTableEnforcesOwnBindCount() throws {
        guard NSClassFromString("MTL4ArgumentTableDescriptor") != nil else {
            throw XCTSkip("MTL4ArgumentTableDescriptor unavailable on this OS")
        }
        let h = MsgExecHarness()
        let dev = h.device()

        let desc = h.handle()
        XCTAssertEqual(h.run([
            h.classMsg("MTL4ArgumentTableDescriptor", "alloc", result: desc),
            h.msg(desc, "init", result: desc),
            h.msg(desc, "setMaxBufferBindCount:", [.u64(2)]),
            h.msg(desc, "setMaxTextureBindCount:", [.u64(1)]),
            h.msg(desc, "setMaxSamplerStateBindCount:", [.u64(0)]),
        ]).err, 0)

        let table = h.handle()
        let errH = h.handle()
        let mk = h.run(h.msg(dev, "newArgumentTableWithDescriptor:error:", result: table, [.object(desc), .outObj(errH)]))
        XCTAssertEqual(mk.err, 0, mk.error)

        // Slot 0 and 1 are within maxBufferBindCount (2).
        XCTAssertEqual(h.run(h.msg(table, "setAddress:atIndex:", [.u64(0), .u64(0)])).err, 0)
        XCTAssertEqual(h.run(h.msg(table, "setAddress:atIndex:", [.u64(0), .u64(1)])).err, 0)

        // Slot 2 is below Metal's global 31-buffer limit, but past this table's maxBufferBindCount (2).
        let bad = h.run(h.msg(table, "setAddress:atIndex:", [.u64(0), .u64(2)]))
        XCTAssertNotEqual(bad.err, 0, "index past MTL4ArgumentTableDescriptor.maxBufferBindCount was accepted")
        XCTAssertTrue(bad.error.contains("not below 2"), bad.error)
    }

    /// A metal-cpp newLibraryWithSource:options:error: compile failure must scrub host/SDK header
    /// paths from NSError.localizedDescription while preserving program_source diagnostics.
    func testMetalCppCompileErrorScrubsHostPaths() {
        let h = MsgExecHarness()
        let dev = h.device()
        // Include an existing system/SDK header or force a compile error referencing an internal path
        // alongside a program_source error.
        let badSrc = h.string("""
            #include <metal_stdlib>
            #line 1 "/Users/host-secret/private.metal"
            int broken_host_line = ;
            #line 10 "program_source"
            kernel void k() { undefined_guest_symbol(); }
            """)
        let lib = h.handle()
        let errH = h.handle()
        let r = h.run(h.msg(dev, "newLibraryWithSource:options:error:", result: lib, [.object(badSrc), .null, .outObj(errH)]))
        XCTAssertEqual(r.err, 0, r.error)

        let descH = h.handle()
        let desc = h.run([
            h.msg(errH, "localizedDescription", result: descH),
            h.msg(descH, "UTF8String"),
        ])
        XCTAssertEqual(desc.err, 0, desc.error)
        let text = desc.cString ?? ""
        XCTAssertFalse(text.contains("/Users/host-secret"), "host path leaked in compile NSError: \(text)")
        XCTAssertFalse(text.contains("broken_host_line"), "non-program_source diagnostic leaked: \(text)")
        XCTAssertTrue(text.contains("program_source") || text.contains("undefined_guest_symbol"),
                      "guest program_source diagnostic should be preserved: \(text)")
    }
}
