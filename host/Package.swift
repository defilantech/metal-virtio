// swift-tools-version: 6.0
// Throwaway spike. Language mode 5 to skip strict-concurrency noise around VZ delegates.
import PackageDescription

let package = Package(
    name: "mvgpu-host",
    platforms: [.macOS("27")],
    targets: [
        // Generic Objective-C message executor for the metal-cpp guest path. Manual reference
        // counting: its handle table owns exactly one reference per object.
        .target(
            name: "MsgExec",
            cSettings: [.unsafeFlags(["-fno-objc-arc"])],
            linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("Metal"), .linkedLibrary("ffi")]
        ),
        // Objective-C executor for the mtlv guest path (llama.cpp).
        .target(
            name: "MtlvExec",
            linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("Metal")]
        ),
        // Plumbing between mvgpu-host and its per-context executors: shared memory, framed
        // messages over a socket pair, spawning.
        .target(name: "ExecIPC"),
        // The Metal executor for one guest context, as its own sandboxed process (design.md 7.2).
        .executableTarget(
            name: "mvgpu-exec",
            dependencies: ["MsgExec", "MtlvExec", "ExecIPC"],
            cSettings: [.unsafeFlags(["-fno-objc-arc"])],
            linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("Metal")]
        ),
        .executableTarget(
            name: "mvgpu-host",
            dependencies: ["MsgExec", "MtlvExec", "ExecIPC"],
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("Metal"),
            ]
        ),
        // Host-only tests of the device's rules, on this Mac's own Metal device (no VM).
        .testTarget(name: "mvgpu-hostTests", dependencies: ["mvgpu-host", "MsgExec", "MtlvExec"])
    ],
    swiftLanguageModes: [.v5]
)
