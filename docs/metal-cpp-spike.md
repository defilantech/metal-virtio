# Spike: Apple's metal-cpp, unmodified, in the Linux guest

## Goal

Code written against [metal-cpp](https://github.com/apple/metal-cpp) builds and runs unchanged in a
Linux VM, with every Metal call executed on the host GPU through this repo's virtio device. The
full API, 1:1, rather than the hand-written subset in `poc/mtlv` (about 40 calls, enough for
llama.cpp).

Scale: metal-cpp for macOS 27.0.1 declares 155 Metal classes, 1,458 Metal selectors and 2,561
Metal method call sites (Foundation adds 197 selectors). This has to be generated, not written.

## Approach

**Apple's headers stay byte-identical.** metal-cpp is header-only. Every method is one call to
`NS::Object::sendMessage<Ret>(obj, sel, args...)`, which casts `objc_msgSend` to the exact function
type and calls it. Beyond that it needs only `sel_registerName`, `objc_lookUpClass`,
`objc_getProtocol`, `dlsym` (for a few constants), `MTLCreateSystemDefaultDevice` /
`MTLCopyAllDevices`, the `MTLIO` compression functions, and clang blocks (27 block literals).

The guest side therefore needs two things:

1. **Shim system headers** (`objc/runtime.h`, `objc/message.h`, `CoreFoundation/CoreFoundation.h`,
   `dispatch/dispatch.h`, `IOSurface/IOSurfaceRef.h`, `mach/mach.h`, `TargetConditionals.h`) that
   declare just enough for the headers to compile on Linux.
2. **A small runtime library** that supplies those functions. `objc_msgSend` is an AArch64
   trampoline. It saves the argument registers (x0 to x8, q0 to q7, and the stack argument area)
   and hands them to a dispatcher. Because metal-cpp calls through exact-type casts, the runtime
   gets no type information at the call. The dispatcher looks the selector up in a **signature
   table generated from the headers** and decodes the arguments with the AAPCS64 rules: HFAs in v
   registers, composites over 16 bytes by reference, and indirect results through x8.

**Remote by default.** Every Metal and Foundation object the guest holds is a proxy for a host
object. A call is classified by its signature:

| Call | Transport |
|---|---|
| returns `void` (encoder state, setters, `commit`, `endEncoding`) | batched into the command stream, no round trip |
| returns an object, on a short list of hot, never-nil calls (`commandBuffer`, `computeCommandEncoder`, ...) | pipelined: the guest picks the handle, no round trip |
| returns an object or a scalar otherwise, or has an `NS::Error**` out-parameter | synchronous round trip (~45 us) |
| needs memory semantics: `newBuffer*`, `contents`, `didModifyRange`, texture `replaceRegion`/`getBytes`, `newLibraryWithSource` and other strings, completion handlers (blocks) | hand-written, using blobs and the shared-memory window as `mtlv` does today |
| presentation: drawables, `CAMetalLayer`, `IOSurface` | defined failure (nil or an error), no display in the guest |

**Host side.** A generic executor in `mvgpu-host` decodes a `MSG` op (receiver handle, selector,
encoded arguments) and makes the call with libffi against the real `objc_msgSend`, laid out by the
receiver's own method signature (checked against the generated allowlist). It sits on the existing virtio-gpu context type and command stream, next to the
`mtlv` ops, which keep working.

## Milestones

1. **Headers build on Linux arm64**, unmodified, with the shim headers: a TU that includes all of
   `Foundation.hpp` and `Metal.hpp` with the private-implementation macros defined.
2. **Generator.** A clang AST dump of metal-cpp on macOS feeds a script that emits the signature
   table, with argument and return kinds and struct layouts, plus a coverage report that puts every
   selector in one of the rows above.
3. **Guest runtime, tested on its own.** Trampoline, dispatcher, proxies. Unit tests call real
   metal-cpp methods through a loopback backend that records the decoded arguments, covering every
   distinct signature shape in the table (no GPU involved).
4. **End to end.** The host `MSG` executor and the guest transport. A metal-cpp compute program
   runs in the VM.
5. **Results.** Conformance and performance below, written up in `docs/poc-results.md`.

## How it is tested (same bar as the llama.cpp work)

- **Conformance diff.** `poc/mtlcpp/tests/conformance.cpp` uses metal-cpp only. It queries device
  properties and family support, builds libraries and pipelines and reads their properties, runs
  compute kernels (elementwise, a threadgroup-memory reduction, a tiled matmul), blits, textures
  (`replaceRegion`, compute writes, `getBytes`) and error paths (bad shader source, missing
  function), and prints everything deterministically. It is built natively against Apple's
  metal-cpp and in the guest against the same headers, and the two outputs must be identical, as
  `test-backend-ops` is today.
- **Performance.** Dispatch rate (tiny kernels, many per command buffer), command buffers per
  second, and a bandwidth kernel: native vs guest metal-cpp vs guest `mtlv`.
- **Coverage.** The generator's report: how many selectors are generic, hand-written or
  unsupported.

## Not in this spike

- Porting llama.cpp's Metal backend to metal-cpp, or running MLX. Both become possible once this
  works, and they are the obvious next proofs.
- Presentation, MetalFX, and Metal 4 beyond what the generic path covers for free.
- Indirect command buffers, residency sets and shared events beyond what is generic. TensorFold
  needs them.
- Where this lives upstream (apple/containerization, metal-cpp, or here). That is the maintainers' call.

## Where it runs

- Generator: on macOS.
- Header build, runtime unit tests and end to end: the standalone Debian VM on the M6 (clang and
  `libblocksruntime-dev` from apt). Containers on the M5 Max were the plan for the GPU-free steps,
  but its container network had no outbound access that day.
- The `mvgpu-host` VM already running on the M5 Max is left alone.

metal-cpp is fetched at a pinned commit (`apple/metal-cpp` `8cdde68`, macOS 27.0.1) by
`poc/mtlcpp/setup.sh`, not vendored, so it is visibly unmodified.

## Progress

- 2026-11-13: plan, `setup.sh`, Linux shim headers, and the generator. First run: 2,589 call sites,
  all selectors resolved; 2,559 (class, selector) entries over 1,632 selectors; **236 distinct
  signature shapes**; 14 structs passed by value, two of them float aggregates (`ClearColor`,
  `SamplePosition`). 16 selectors take different types depending on the receiver (for example
  `setTexture:atIndex:` takes an object on encoders and a `ResourceID` on Metal 4 argument tables),
  so the table is keyed by class and selector. Transport split: 1,078 async, 12 pipelined, 1,376
  sync, 73 hand-written (31 take blocks, 23 raw pointers), 19 presentation-only. Details:
  `poc/mtlcpp/gen/out/coverage.md`.
- 2026-11-13, milestone 1 done: all of Apple's Foundation, Metal and QuartzCore headers, unmodified,
  compile, link and run on Linux arm64 (Debian 13, clang 19) against the shims and the runtime
  (`tests/compile_all.cpp`, with the private implementation, so every selector and class registers
  at startup). Two shim facts it took: Linux compilers spell the architecture `__aarch64__` while
  metal-cpp checks `__arm64__` (the shim defines it, else `#error "Unsupported architecture!"`), and
  `MTLAccelerationStructureTypes.hpp` gets `INFINITY` through `CoreFoundation.h` including
  `math.h`. MetalFX is left out (it needs Apple's simd headers).
- 2026-11-13, runtime ABI: the `objc_msgSend` trampoline and AAPCS64 decoder pass all **236**
  generated shape tests (`make test`): every distinct signature in metal-cpp, called through the
  real `sendMessage` with the exact types metal-cpp instantiates, decodes byte-for-byte and returns
  correctly to the caller. Checked that the tests catch errors: shifting the argument registers by
  one, reading float aggregates from x registers, or reading large structs by value instead of by
  reference each makes the run fail.
- 2026-11-13, milestone 4, end to end on the M6: `tests/compute.cpp`, metal-cpp only, built
  unmodified for Linux and run in the VM, prints **exactly what the native build prints** on the
  same Mac. That covers device properties and GPU family support (through `sendMessageSafe`),
  library and pipeline creation and their properties, three kernels (elementwise, `setBytes`
  constant, threadgroup-memory reduction over 1 Mi floats, output hashes equal), a blit fill and
  copy, and the bad-shader error path (code 3, `MTLLibraryErrorDomain`).
  - Host: `host/Sources/MsgExec`, `NSInvocation` against the receiver's own method signature, over
    a handle table the guest assigns. It is ring-1 op 9 (`MSG_BATCH`) next to the `mtlv` ops, on
    its own queue per context.
  - Guest: `runtime/transport_virtio.cpp`. Calls returning nothing are batched and sent with the
    next call that needs an answer. Lifetime is counted in the guest. Shared buffers are blobs, so
    `contents()` is local. Errors from batched calls surface at the next synchronous call, and the
    host stops the batch at the first refusal.
- 2026-11-13, performance (milestone 5, first half). `tests/bench.cpp` (metal-cpp) and
  `tests/bench_mtlv.cpp` (the same workloads through `mtlv`), run by `poc/mtlcpp/bench.sh`: native
  on the M6, then in the VM on the same Mac. Medians of three runs; raw output in
  `docs/results/2026-11-13-m6/metal-cpp-bench/`.

  | | native | guest metal-cpp, first version | guest metal-cpp, now | guest `mtlv` |
  |---|---|---|---|---|
  | sync call (one round trip) | 0 µs | 47.6 µs | 35.3 µs | 33.7 µs |
  | empty command buffer, waited | 12.8 µs | 111.7 µs | 53.4 µs | 58.2 µs |
  | one dispatch, waited | 104 µs | 284 µs | 142 µs | 150 µs |
  | token loop: 100 dispatches, waited, status read | 179 µs | 917 µs | 268 µs | 234 µs |
  | dispatch rate (20,000 small dispatches) | 1.56 M/s | 0.20 M/s | 1.19 M/s | 1.42 M/s |
  | bandwidth (256 MiB copy kernel) | 148 GB/s | 134 GB/s | 146 GB/s | 144 GB/s |

  The first version spent its time in round trips and in per-message overhead on both sides. What
  changed, in order of effect:
  - **Host, per message (roughly 1 µs to 0.2 µs, estimated from the dispatch-rate runs).** Names (selectors, classes) go over the wire once
    per context as ids. Each (class, selector) pair is resolved once: allowlist verdict, method
    signature, argument types, and a prepared libffi call to `objc_msgSend` (from the macOS SDK)
    in place of a new `NSInvocation` per message. Handles live in a C hash table instead of an
    `NSMutableDictionary` keyed by `NSNumber`.
  - **Round trips.** `commandBuffer`, encoders, `alloc` and `init` are pipelined: the guest picks
    the result's handle and does not wait. `waitUntilCompleted` brings the command buffer's final
    status back with it, so the `status()` and `error()` that follow need no round trip. A token
    is now one round trip, as with `mtlv`.
  - **Guest, per message (about 1.2 µs to 0.1 µs, from the runtime's own counters).** One direct-mapped cache per (class, selector)
    holds the signature, the parsed argument kinds and the transport's facts about the call.
  - **Overlap.** Batches past 128 KiB go to the host without waiting (one in flight), so the host
    runs one while the guest encodes the next. If such a batch fails, the host reports it at the
    next batch the guest waits for and skips the batches in between.

  A message to an object the host could not create (a pipelined call that returned nil) does
  nothing, as in Objective-C. The guest's pointer for it is not null, the one visible difference
  from native.

  Also fixed along the way: **autorelease pools are now real in the guest.** Objects returned +0
  (and those sent `autorelease`) are released when the innermost pool drains, and the host drops
  them. Before, every command buffer and encoder stayed in the host's handle table for the life of
  the process. And the generator now covers metal-cpp's template accessors
  (`NS::Array::object<T>()`, `NS::Dictionary::object<T>()`, `NS::Enumerator<T>`), which have no
  instantiated call in the AST; the host refused `objectAtIndex:` until then.

  Where the remaining gap is: the token loop costs metal-cpp ~35 µs more than `mtlv` and ~90 µs more
  than native. The guest share is now about 40 µs per 400 messages; the rest is the host making each
  Metal call through libffi and the virtio round trip. `mtlv` sends compact commands it replays with
  direct calls. Next ideas, not done: direct `objc_msgSend` casts for the dozen hottest signatures
  on the host, and starting the host's encoding before the guest's `commit` arrives.

- 2026-11-13, blocks (completion handlers and the like). `tests/handlers.cpp`, metal-cpp only, is
  identical natively and in the VM: completed and scheduled handlers (run by the time
  `waitUntilCompleted` returns, and handed the same `CommandBuffer*`), 50 command buffers with a
  handler each, asynchronous library compilation (success, and failure with its error code),
  asynchronous pipeline creation, and a shared-event notification through a
  `SharedEventListener`.
  - A block crosses as a callback id. The guest keeps it (`_Block_copy`); the host hands Metal a
    block of its own that posts an event when called, with object arguments retained. The guest
    waits for events on ring 0 (`MTLV_OP_MSG_EVENTS`) so the wait never holds up ring-1 queries,
    and a guest thread runs each block. Object arguments arrive as the guest's own handle when it
    still holds that object, else as a new host-picked handle the guest drops after the call.
  - The block's parameter types come from metal-cpp's declarations: `gen.py` emits them for the
    guest (`mtlcpp_blocks`) and for the host (`kBlocks` in the allowlist). The host never takes
    them from the guest, since treating an integer as an object would crash the host. 26 block
    parameters are covered; the deallocator of `newBufferWithBytesNoCopy` (a raw pointer) is not.
  - Every reply carries the number of events the host has posted, and `waitUntilCompleted`
    returns only after the guest has run that many.
  - Found by this test: `commit`, `setSignaledValue:` and calls that start asynchronous work with
    a handler return nothing, so the guest batched them until the next call that waits for an
    answer, and a program waiting only for a handler hung. These now send the batch at once
    (without waiting for an answer). Cost: about 15 µs on a single waited dispatch, within noise on
    the token loop.
  - A handler that makes a synchronous call while another thread waits in a host call used to
    stall until that wait ended; with a channel per thread (below) it no longer does.

- 2026-11-13, wider conformance. `tests/conformance.cpp`, metal-cpp only, is identical natively and
  in the VM. `poc/mtlcpp/check.sh` runs everything (header build, ABI shapes, escape tests, and
  each conformance program natively and in the guest, repeated); its last run passed, output in
  `docs/results/2026-11-13-m6/metal-cpp-conformance/` (`check.log`). It covers:
  - descriptors made with `alloc()->init()` (texture, sampler, heap, render pipeline) and class
    factories (`texture2DDescriptor`, `renderPassDescriptor`);
  - textures: `replaceRegion` and `getBytes` (whole and sub-region), a compute kernel writing a
    texture, linear sampling, blits between textures and buffers including a private texture,
    and mipmap generation;
  - function constants (int, bool, float);
  - argument buffers, both by GPU address (`gpuAddress()` written from the CPU, `useResource`)
    and through `MTLArgumentEncoder`;
  - an `MTLEvent` ordering two command buffers on different queues, and a shared event the CPU
    signals to release a waiting command buffer;
  - a heap and a buffer from it;
  - an offscreen render pass (pipeline, clear color, vertex bytes, a triangle) read back;
  - arrays: `setBuffers:offsets:withRange:` (objects and offsets), `useResources:count:usage:`,
    `NS::Array::array(objects, count)`. 83 array arguments are covered by generated rules;
  - `MTL::CopyAllDevices()` and metal-cpp's exported constants (below).

  What it took:
  - **Pointer arguments sized by other arguments** (texture data, function constant values, the
    `set*Bytes` family) follow one rule table in `mtlcpp_wire.h`, so both sides compute the same
    size from the region, the row and image strides, the texture's pixel format, or the data type.
    The host refuses input that does not cover it, and for `getBytes` hands Metal a buffer of
    exactly that size and returns it (up to 3 MiB, the reply blob's limit). The 2D variants accept
    one image only. Compressed pixel formats are refused for now.
  - **Availability macros.** The macOS SDK defines `__MAC_OS_X_VERSION_MIN_REQUIRED` and
    `__MAC_26_0`; the shim did not, so in the guest `MTL::CopyAllDevices()` returned null and
    metal-cpp's constants took a `dlsym` path that finds nothing. The shim now defines them as the
    macOS 27 SDK does, and its `objc/runtime.h` includes them, as Apple's does: `NSPrivate.hpp`
    checks them before anything else would bring them in.
  - **Exported constants** (error domains, user-info keys, counter names: 44 objects and 3
    integers) are generated. In the guest each object constant is a static proxy the host resolves
    on first use by `dlsym` of that exact name, which must be on the generated list, so it is the
    same host object as natively. The integers carry their native values. The three device
    hot-plug notification names stay null (metal-cpp looks those up with `dlsym` itself).

  Two host bugs found here:
  - **A guest process that exits kept its context's state on the host.** Its pending fences
    (including an unanswered event wait) stayed in the per-ring completion list, so the next
    process, which gets the same context id, queued behind them forever. Context destroy now
    returns those queue elements, withdraws the event wait and frees the executor.
  - **Freeing that executor then crashed the host.** A process that exits mid-encode leaves an
    encoder open, and Metal aborts the process when an encoder is freed without `endEncoding`. The
    host now tracks open encoders and ends them before releasing them, at teardown and when the
    guest drops one. This is one case of a general problem: Metal aborts on many kinds of misuse,
    so a guest can still take the host down. The answer is the per-context executor process from
    design.md 7.2, which is now the most important open item.

- 2026-11-13, libraries from files, and freeing shared buffers. `tests/metallib.cpp` loads a
  `.metallib` built ahead of time on a Mac with Xcode (`make-metallib.sh`; the M6 has only the
  command line tools, which lack the Metal compiler), runs its kernels, tries a path that does not
  exist, and reloads it 20 times while making and freeing 1 MiB shared buffers. Identical natively
  and in the VM.
  - `newLibraryWithFile:` never reaches the host, which refuses anything that names a host path.
    The guest reads the file and sends its bytes in a blob as `newLibraryWithData:`; the host
    hands Metal a copy as `dispatch_data_t` (an argument kind it accepts for that one selector).
    This is how MLX and llama.cpp load the libraries they ship.
  - Releasing a shared buffer now unmaps and closes its blob, so the host frees the memory. Before,
    every shared buffer the guest ever made stayed allocated.

- 2026-11-13, **MLX runs in the VM on its Metal backend, identical to native.** MLX (commit in
  `poc/mlx/MLX_COMMIT`), built in the Linux guest against this runtime, runs `poc/mlx/mlx_check.cpp`
  and prints exactly what the same program prints natively on the M6, three runs out of three
  (`docs/results/2026-11-13-m6/mlx/`). The program covers kernels MLX compiles at run time
  (elementwise, reductions, softmax, matmul at 64 and 512 and in fp16, sort) and kernels from its
  precompiled `mlx.metallib` (layer norm, RMS norm, RoPE, attention, random). The native build
  gives the same output on the M5 Max. MLX is built with its NAX kernels, as natively, so the
  matmul and attention paths are the neural-accelerator ones on the M6.
  - What MLX needed from MLX: `poc/mlx/mlx-linux.patch`, about 30 lines. An opt-in
    (`MLX_METAL_LINUX`) to keep the Metal backend off macOS; an IOKit guard (the guest has no
    IORegistry; only the GPU core count used it); `sysctl` and the page size on Linux; and building
    with the two inputs only Apple's Metal compiler can make, taken from a Mac build of the same
    commit: `mlx.metallib` and the generated JIT sources (plain C++). One more line steps aside for
    metal-cpp 27, which now defines `std::hash<NS::SharedPtr>` itself (MLX pins metal-cpp 26).
  - Built with libc++, as on macOS: MLX relies on libc++ behaviour that GNU libstdc++ lacks
    (returning a `std::tuple` as a `std::pair`). The runtime has a libc++ build for this
    (`make STDLIB=-stdlib=libc++ OUT=out-libcxx`).
  - What MLX needed from this runtime, all added on the way here: libraries from files, freed
    blobs, arrays (residency sets), completion handlers, autorelease pools, exported constants.
  - Speed: the program takes 0.1 s in the guest (2,351 messages, 373 round trips, much of it
    one-time pipeline setup) and 0.02 to 0.05 s natively.
  - **Open: the first run after the build did not finish within 300 s**, with no host error
    logged; 13 runs since all took about 0.1 s, identical to native. Ruled out so far: cold shader
    compiles (a never-cached source compiles in 9 ms through the guest, as natively, and a
    cold-cache native MLX run takes 1.6 s), cold paging of the binary over virtio-fs (0.085 s with
    the guest page cache dropped), and MLX's fences (their completion handlers are empty). Next
    time it will leave evidence: `check.sh` runs MLX repeatedly and, through `run-guarded.sh`,
    dumps each guest thread's wait point and kernel stack and samples `mvgpu-host` on a timeout.
  - Signaling from another thread was not covered when this landed; it is now (next entry).

- 2026-11-13, **threads.** One guest thread blocked in a host call no longer holds up the others.
  `tests/threads.cpp`, identical natively and in the VM: a shared-event wait released by another
  thread's CPU signal, `waitUntilCompleted` on a command buffer gated by an event another thread
  signals, the main thread waiting on an event a completion handler signals, and four threads
  encoding and waiting on their own queues at once. Before this, the first three deadlocked until
  their timeouts.
  - Guest: each thread gets a channel of its own, a virtio ring (16 per context: ring 0 for
    callback events, the rest shared out to threads) and a reply blob, so threads wait on their own
    fences and read their own replies. The transport lock now covers encoding and sending only; it
    is let go while a thread waits for its answer.
  - Host: the three calls that block until the GPU or another thread gets somewhere
    (`waitUntilCompleted`, `waitUntilScheduled`, `waitUntilSignaledValue:timeoutMS:`) run off the
    context's serial queue; the rest of their batch resumes on it afterwards, and other threads'
    batches run meanwhile, as they would natively. Each batch names the reply blob to answer in.
  - At most 16 such waits per context are in flight on the host; past that a wait is refused, so
    a guest cannot park waits that never end on all of the host's shared threads.
  - The runtime is linked into MLX statically, so a wire change needs MLX relinked;
    `build-guest.sh link` does it and `check.sh` runs it first.
  - **What correctness cost in speed.** Medians of three, same run
    (`docs/results/2026-11-13-m6/metal-cpp-bench/after-threads/`):

    | | native | metal-cpp at 8c1a7ae | metal-cpp now | `mtlv` |
    |---|---|---|---|---|
    | 100 dispatches per command buffer, waited | 178 µs | 268 µs | 281 µs | 233 µs |
    | one dispatch, waited | 104 µs | 142 µs | 153 µs | 145 µs |
    | empty command buffer, waited | 12 µs | 53 µs | 55 µs | 58 µs |
    | dispatch rate | 1.57 M/s | 1.19 M/s | 1.08 M/s | 1.40 M/s |

    Two of the fixes above cost time on every waited command buffer: `commit` now goes to the host
    at once (an extra submission when a wait follows right away), and a blocking wait now runs off
    the context's queue (a thread hop there and back). Tried and dropped: polling the command
    buffer's status for up to 200 µs before the hop (token loop 283 µs, but dispatch rate fell to
    0.72 M/s and an empty command buffer rose to 60 µs; polling status seems to slow Metal's own
    completion path), and raising the host queues' priority (no change). One more regression was
    the guest's, now fixed: a per-call scan of the pointer-size rules for every object argument
    (dispatch rate 0.92 to 1.08 M/s once the lookup moved to a per-selector cache).

## The executor in its own sandboxed process (design.md 7.2), 2026-11-13

Why: Metal ends its process on API misuse (an encoder freed open, a commit with an encoder still
open, ...), and that process was `mvgpu-host`, so one guest program could stop the device for every
guest. A compromised executor also ran with everything `mvgpu-host` can reach. And blobs were not
owned by contexts: a guest could name another context's blob by number.

What changed, for the metal-cpp path (the `mtlv` path stays in-process for now):

1. **One executor process per guest context** (`mvgpu-exec`, built next to `mvgpu-host`), started
   on the context's first metal-cpp message and connected by a UNIX socket pair (`ExecIPC`). It
   runs `MsgExec` exactly as before. `mvgpu-host` forwards each message batch and event wait and
   writes the replies and events into the guest's blobs itself.
2. **Blob memory is POSIX shared memory** (`shm_open`, unlinked at once) instead of anonymous
   `mmap`, so the same pages can be handed over by descriptor. `mvgpu-host` still maps them into
   the guest window by pointer.
3. **Blobs by ownership.** The executor asks for a blob when it needs one (a shared buffer, library
   data) and gets its memory only if its own context created it; it wraps it with
   `newBufferWithBytesNoCopy`. The reply, event and setup blobs `mvgpu-host` writes into are now
   checked the same way. Before, a guest could name another context's blob for any of them.
4. **Sandboxed.** Before touching Metal the executor enters a sandbox profile: no network, no
   starting processes, no reading under `/Users` or `/Volumes` (except its own directory), no view
   of other processes, and only a private directory to write (`mvgpu-host` makes one per executor,
   mode 0700, and passes it as `TMPDIR` and `HOME`; the user-wide cache and temp directories are
   closed, so the executor runs without Metal's on-disk shader cache). It leads its own process group.
   It checks itself and reports to `mvgpu-host`, which sends it no guest work until that report
   arrives with every check denied, and ends it otherwise. (The first `check.sh`
   run, before the private directory, had all 16 executors report reading the home directory,
   writing outside the temp dirs, network, and starting processes denied.) One finding: CoreFoundation builds the main bundle on first use by reading
   the executable's path and its parents, and IOSurface (under Metal) crashes on the NULL it gets
   in the sandbox, so the executor creates the main bundle before entering it.
5. **Crash isolation.** `tests/crash.cpp` commits a command buffer with an encoder still open,
   which natively aborts the process (`failed assertion 'commit command buffer with uncommitted
   encoder'`). In the guest the context's executor dies of the same assertion (signal 6); the
   guest program gets `executor stopped: killed by signal 6` from its next calls and carries on;
   the host keeps running, and the next program is identical to native. `check.sh` runs this.
   Both ends of the socket ignore SIGPIPE, so a write to a dead executor is an error, not a signal
   that would take `mvgpu-host` down with it.
6. **Measured** (`MVGPU_EXEC=inprocess` keeps the old path for comparison; medians of three on the
   M6, `docs/results/2026-11-13-m6/metal-cpp-bench/executor-*`):

   | | in-process | own process | cost |
   |---|---|---|---|
   | sync call (one round trip) | 34.5 µs | 49.3 µs | +15 µs |
   | empty command buffer, waited | 54.5 µs | 64.2 µs | +10 µs |
   | 100 dispatches per command buffer, waited | 281 µs | 298 µs | +6% |
   | dispatch rate | 1.06 M/s | 0.97 M/s | -9% |
   | a whole short program (`compute`) | 0.015 s | 0.053 s | +38 ms |

   Each round trip pays two socket hops and two thread wake-ups; each guest process pays for
   starting its executor (the spawn itself is under a millisecond; the rest is the sandbox and
   Metal's own setup). Ideas, not done: a shared-memory ring with a doorbell in place of the
   socket, and a pre-started executor waiting for the next context. Per design.md 7.2, whether
   this cost is acceptable is a decision for the maintainers, with these numbers.

The first profile allowed everything it did not deny; it is deny-by-default now (next section).
The `mtlv` path still runs in-process.

## 2026-11-14: a deny-by-default sandbox, Metal 4, texture data, forged GPU addresses, an MLX hang, a real model

Raw outputs: [results/2026-11-14-m6/](results/2026-11-14-m6). `check.sh` PASS with everything below
in it.

### The executor's sandbox denies by default

The profile starts from `(deny default)` and imports the system base profile, modeled on the one
macOS ships for the paravirtualized GPU process that serves macOS guests
(`/System/Library/Sandbox/Profiles/com.apple.gpusw.ParavirtualizedGraphicsGPUTask.sb`). It allows:

- opening the two IOKit user clients Metal uses (`IOSurfaceRootUserClient`, `IOGPUDeviceUserClient`);
- looking up the shader compiler service and `gpumemd` (`com.apple.MTLCompilerService`,
  `com.apple.gpumemd.source`), and reading global preferences;
- reading the executable's own directory (Metal's IOSurface setup reads the main bundle);
- reading and writing its private directory, and nothing else (2026-11-22: the profile used to allow
  the per-user cache and temporary directories, which every app of the user shares, including
  Metal's own shader cache; Metal compiles and runs without that cache, logging
  `sandbox_extension_issue_file failed` once);
- no information about other processes: `process-info` on other processes, process listing and the
  `kern.proc` sysctls are denied (`system.sb` allows them). The profile still lets a process read
  others of its own process group, so each executor leads a group of its own (2026-11-22: they used
  to share the device's, which left the device's arguments and every sibling executor readable). The
  self-check reads the device process's arguments and path, which it would otherwise reach.

Everything else is denied. The self-check has a fifth probe that only deny-by-default stops,
looking up an unrelated Mach service (the pasteboard); all 22 executors in the check reported all
five denied.

### A forged GPU address reaches another guest only if their executors share a process

Metal 4 binds memory by GPU address (`MTL4::ArgumentTable::setAddress`), and a guest can put any
number there, or in an argument buffer. `tests/forge.cpp` holds a buffer of a known pattern in one
guest program and reads it by address from a second (and, as a control, from another queue in the
same program):

| | another guest program's buffer | another queue, same program |
|---|---|---|
| native, two processes | 0 of 1024 values | 1024 of 1024 |
| guest, executors in `mvgpu-host` (`MVGPU_EXEC=inprocess`) | **1024 of 1024** | 1024 of 1024 |
| guest, an executor process per guest context (default) | 0 of 1024 | 1024 of 1024 |

No GPU error in any case. With the executors in the VM process, any guest program could read and
write any other's GPU memory by naming an address. The executor process per guest context gives
each its own GPU address space, which is what makes a forged address harmless; this matters more
than the crash isolation it was built for. `check.sh` runs the cross-program case.

### Metal 4

`tests/metal4.cpp`: the MTL4 command queue, command allocators and command buffers, a library and
pipeline from the Metal 4 compiler, argument tables bound by GPU address, residency sets, barriers
between dispatches in one encoder, a commit feedback handler, two command buffers in one commit,
and an allocator reset and reused. Identical to native. Not covered yet: Metal 4 render and
machine-learning encoders, counter heaps.

### Texture data

- **Compressed formats.** The shared size rule works in storage blocks now
  (`mtlcpp_format_block`): BC1 to BC7, ETC2 and EAC, ASTC at every block size in LDR, sRGB and HDR.
  PVRTC stays refused (Metal takes no row stride for it). `tests/textures.cpp` uploads, reads back
  and decodes 11 formats at 30x18, which is not a whole number of blocks for any of them, and reads
  the last, partial block by itself.
- **Readbacks over 3 MiB.** A byte output bigger than a reply holds goes through a blob the guest
  makes for it (`MTLCPP_ARG_OUTBLOB`): the host checks that the asking context owns the blob and has
  Metal write straight into it. Tested at 8 and 16 MiB, 2D and 3D.

### An MLX hang, found and fixed

MLX hung about once in 25 to 40 runs (what the doc called the first-run stall). Two diagnostics
caught it: `run-guarded.sh` now dumps every guest thread's backtrace at the time limit (when the
guest has gdb), and `check.sh` samples the executors while the program is still hung, not after
it is killed. The cause was a lock-order inversion in the guest runtime
([backtrace](results/2026-11-14-m6/check/mlx-hang-backtrace.txt)): the events thread freed a
finished completion handler while holding the callbacks lock, and freeing it freed what it
captured, MLX's buffers, whose release takes the transport lock; meanwhile a thread holding the
transport lock was adding a handler, which takes the callbacks lock. The host was idle throughout.

`tests/threads.cpp` reproduces it every time (2,000 handlers whose captured state releases Metal
objects, added while others finish): 3 of 3 guest runs hung before the fix, 5 of 5 pass after.
The events thread now frees handlers with no lock held. MLX: 100 of 100 runs identical since.

Also fixed: with `MVGPU_EXEC=inprocess`, the executor's blob lookups did not check that the asking
context owned the blob.

### A real model: SmolLM2-360M, same tokens as native, 9.4 vs 5.85 ms per token

`poc/mlx/mlx_llm.cpp` runs a Llama-architecture model on MLX from its safetensors, written against
MLX's C++ API (mlx-lm is Python): greedy decoding of 32 tokens after "The capital of France is".
In the guest it produces the same 32 tokens as natively and the same first-step logits (a hash
over all 49,152 values), 3 runs of 3: "the city of Paris. It is the largest city in France and the
second largest in Europe. It is also the capital of the French Republic. It is the". `check.sh`
runs it when the model is in `vm/models/SmolLM2-360M`.

At first decode took 64 ms per token in the guest against 5.85 ms natively. A new stats level
(`MTLCPP_STATS=2`: the calls that waited for the host, by class and selector) showed about 1,000
round trips per token, nearly all for answers that do not change:

| what MLX asked | round trips per token | now |
|---|---|---|
| the device's `maxBufferLength`, on every allocation | 494 | answered in the guest after the first |
| a pipeline's `maxTotalThreadsPerThreadgroup`, on every dispatch | 350 | answered in the guest after the first |
| creating a buffer over guest memory | 50 | not waited for |
| a new buffer's `heap` and `allocatedSize` | 100 | known to the guest when it makes the buffer |
| a command buffer's `status`, in its completion handler | 38 | sent with the completion event |
| `newFence` (and `newEvent`, `newSharedEvent`) | 19 | pipelined, like `commandBuffer` |

- **Constant answers.** The host marks a reply constant (`MTLCPP_RET_CONSTANT`) when the getter is
  on a short list of values fixed for an object's lifetime, decided by the receiver's protocols,
  since a guest can hold an object without knowing its class (MLX takes its device from
  `MTLCopyAllDevices()`). The guest keeps the answer until it frees the object; object answers are
  kept only when nil. The list (`constant_getter` in `MsgExec.m`): the device's `maxBufferLength`,
  `maxThreadgroupMemoryLength`, `maxThreadsPerThreadgroup`, `hasUnifiedMemory`, `registryID`;
  pipeline states' `maxTotalThreadsPerThreadgroup`, `threadExecutionWidth`,
  `staticThreadgroupMemoryLength`; resources' `heap`, `heapOffset`, `storageMode`, `cpuCacheMode`,
  `hazardTrackingMode`, `resourceOptions`, `allocatedSize`; buffers' `length`, `gpuAddress`;
  textures' size, format, type, mipmap and array counts, sample count and usage.
- **Completed status with the event.** When Metal calls a completed handler and the command
  buffer's status is Completed (final), the event says so (`MTLCPP_EVENT_COMPLETED`) and the guest
  answers `status` from that, as it does after `waitUntilCompleted`.

The whole run now makes 179 round trips (from 33,965), and decode takes 9.4 ms per token (106
tokens/s) against 5.85 ms (171 tokens/s) natively. What is left is mostly the guest's cost per
message: MLX sends about 17,000 messages per token, at about 0.5 µs each in the guest.

One race found on the way: a program that releases a command buffer before it completes (MLX
does) let the guest drop the buffer's handle while a completion event naming it was in flight, so
the handler's `status()` went to a handle the host no longer had. Fewer round trips made it likelier
(about 7 per run). The guest now keeps a handler's receiver until the handler's last call, as
Metal keeps the command buffer until its handlers have run, so the handler gets the program's own
object.

The micro-benchmark's "sync call" used to read `maxThreadgroupMemoryLength`, which the guest now
answers itself after the first call; it reads `currentAllocatedSize` instead, which can change.
Medians of three, same M6 and VM ([raw](results/2026-11-14-m6/bench)):

| | native | guest metal-cpp | guest `mtlv` |
|---|---|---|---|
| sync call (a value that can change) | 0 µs | 49.8 µs | 33.4 µs |
| empty command buffer, waited | 11.5 µs | 65.7 µs | 57.7 µs |
| one dispatch, waited | 83 µs | 165 µs | 146 µs |
| 100 dispatches per command buffer, waited | 170 µs | 298 µs | 234 µs |
| dispatch rate | 1.59 M/s | 0.96 M/s | 1.39 M/s |
| bandwidth | 146 GB/s | 145 GB/s | 145 GB/s |

The metal-cpp column includes the executor process (about 15 µs per round trip); `mtlv` runs
in-process.

### Known difference: `allocatedSize` of a small shared buffer

A probe of `length`, `allocatedSize` and `heap` for shared and private buffers from 1 byte to 3 MB
([native](results/2026-11-14-m6/check/buffer-properties-native.txt),
[guest](results/2026-11-14-m6/check/buffer-properties-guest.txt)) matches native except in one
case: a shared buffer under 16 KiB reports 16384 in the guest and its own length natively. Natively
Metal packs small shared buffers together; in the guest each one is its own no-copy buffer over a
page-aligned piece of guest memory (host pages are 16 KiB), so 16384 is what it really takes.
Matching native means packing small buffers into one blob, which needs a way to make an `MTLBuffer`
at an offset inside a no-copy allocation.

## Security (the guest is untrusted)

A generic message path is a VM escape unless the host restricts it. `MsgExec` runs a message only
if all of these hold:

- **Allowlisted pair.** The (class or protocol, selector) pair is on the allowlist that `gen.py`
  emits from metal-cpp (`host/Sources/MsgExec/mtlcpp_allowlist.inc`). An instance receiver has to
  conform to the entry's protocol or class, and a class receiver has to be one of the classes
  metal-cpp itself names.
- **Nothing that reaches the host's files, processes or Mach ports.** The allowlist leaves out 169
  metal-cpp entries: URLs, files, paths, bundles, process info, notification centers, `MTLIO`,
  shared-event handles, `setOwner`, serialization, IOSurface and presentation.
- **Every argument's kind fits the method's real type:**
  - plain values only for numbers or structs of numbers;
  - bytes only for `const` pointers, with C strings NUL-terminated and `setBytes`-style lengths
    covered by the bytes actually sent;
  - objects only where the method takes an object, never a block; a block only where the method
    takes one whose parameters the generated table describes;
  - out-parameters only where metal-cpp declares a single object written back (`NS::Error**`,
    pipeline reflection; generated `kOutParams`), never for a `const` array or an output array;
  - NULL only for objects, selectors, C strings and those out-parameters, never for a pointer
    Metal may write through;
  - arrays (objects, offsets, LOD clamps) only with the length their count or `NSRange` argument
    gives, by generated rule.
- **No host pointers back to the guest.** Methods that return a raw pointer are not forwarded.
- **Names are checked when they are defined.** A selector name gets a host selector only if it is
  on the allowlist, and a class name a host class only if metal-cpp names it, so a guest cannot
  register arbitrary selectors in the host process.

`tests/escape.cpp` sends hand-built messages that skip metal-cpp. It tries `+[NSTask ...]`,
`-[NSString writeToFile:...]`, `newLibraryWithURL:`, a `setBytes` claiming 1 MiB with 4 bytes
sent, a raw value for an out pointer, an object for a block, a `replaceRegion` claiming 8 KiB with
4 bytes sent, an out-parameter where Metal reads an array of 1000, and NULL where Metal writes. All
are refused, and a legitimate call afterwards still works. It also checks that an exception thrown inside an allowed
host call (`objectAtIndex:` past the end) is caught and reported through the libffi path, not a
host crash.

Fixed on 2026-11-13, found while adding arrays: the generated table gave `NS::Error**` and
`const MTL::Resource* const*` the same kind, and the host accepted an out-parameter for either. A
guest could send `useResources:count:usage:` with an out-parameter and a count of 1000, and Metal
would read 1000 object pointers starting at one slot on the host's stack; or pass NULL for a pointer
Metal writes through. Input arrays now have their own kind and travel as handle lists, the host
takes an out-parameter only where `kOutParams` lists one, and `tests/escape.cpp` covers both.

What this does not cover yet:

- The Metal API itself (shader compiler, driver) remains the attack surface, as for WebGPU. The
  executor that faces it runs in its own process per guest context, under a deny-by-default
  sandbox that leaves it Metal's two IOKit user clients, the shader compiler service and `gpumemd`,
  its own directory and its private directory. A guest still reaches the compiler service and the
  GPU driver through Metal.
- The `mtlv` path's executor still runs in `mvgpu-host`, so the device takes one mtlv tenant at a
  time unless the operator opts in (see [../SECURITY.md](../SECURITY.md)).

## Next

- The guest's cost per message (MLX sends about 17,000 per token, about 0.5 µs each in the guest),
  and the executor's round trip (+15 µs) and start (+38 ms): a shared-memory doorbell in place of
  the socket, a pre-started executor.
- The `mtlv` path out of process too, and the apple/container patch moved to this host (it carries
  the earlier device files, with the executor in the runtime helper).
- Packing small shared buffers into one blob (`allocatedSize` above), if Metal offers a way.
- Metal 4 render and machine-learning encoders; MLX's own test suite.

