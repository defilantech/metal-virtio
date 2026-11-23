import Darwin
import Foundation
import XCTest

@testable import mvgpu_host

/// The standalone harness shares the repo with its guest. Guest root must not be able to change anything
/// the host later runs: the repo is shared read-only, guest output goes to a separate work directory, and
/// mvgpu-host refuses to start an executor that lives inside a share or that others can replace.
final class HarnessTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mvgpu-harness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("repo/host/.build/release"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("outside/release"), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func executable(_ rel: String, mode: mode_t = 0o755) throws -> String {
        let f = root.appendingPathComponent(rel)
        try "#!/bin/sh\n".write(to: f, atomically: true, encoding: .utf8)
        chmod(f.path, mode)
        return f.path
    }

    private var repo: String { root.appendingPathComponent("repo").path }

    func testExecutorInsideAShareIsRefused() throws {
        let p = try executable("repo/host/.build/release/mvgpu-exec")
        XCTAssertFalse(executorPathIsSafe(p, shares: [repo]))
    }

    func testExecutorOutsideSharesIsAccepted() throws {
        let p = try executable("outside/release/mvgpu-exec")
        XCTAssertTrue(executorPathIsSafe(p, shares: [repo]))
    }

    func testGroupWritableExecutorIsRefused() throws {
        let p = try executable("outside/release/mvgpu-exec", mode: 0o775)
        XCTAssertFalse(executorPathIsSafe(p, shares: [repo]))
    }

    func testExecutorInAWritableDirectoryIsRefused() throws {
        let p = try executable("outside/release/mvgpu-exec")
        chmod(root.appendingPathComponent("outside/release").path, 0o777)
        XCTAssertFalse(executorPathIsSafe(p, shares: [repo]), "others could replace it")
    }

    func testSymlinkIntoAShareIsRefused() throws {
        let real = try executable("repo/host/.build/release/mvgpu-exec")
        let link = root.appendingPathComponent("outside/release/mvgpu-exec").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        XCTAssertFalse(executorPathIsSafe(link, shares: [repo]))
    }

    func testAShareWhoseNameIsAPrefixIsNotConfused() throws {
        let p = try executable("outside/release/mvgpu-exec")
        XCTAssertTrue(executorPathIsSafe(p, shares: [root.appendingPathComponent("out").path]))
    }

    func testDefaultShareIsReadOnly() {
        var o = RunOptions()
        o.share = repo
        XCTAssertEqual(shareSpecs(o), [ShareSpec(tag: "spike", path: repo, readOnly: true)])
        o.work = root.appendingPathComponent("repo/vm/work").path
        XCTAssertEqual(shareSpecs(o), [ShareSpec(tag: "spike", path: repo, readOnly: true),
                                       ShareSpec(tag: "work", path: o.work!, readOnly: false)])
    }
}
