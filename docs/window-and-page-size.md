# The shared-memory region, the 64-bit PCI window, and guest page size

Two questions that turned out to be connected only by the order I asked them in: why the
shared-memory region stops at 8 GiB, and whether the guest's page size matters. The first is a
property of the guest's PCI address space. The second doesn't change the region or the speed, but it
does change how often a guest survives heavy host swap.

## The 8 GiB ceiling is the guest's 64-bit PCI window

Under EFI boot, any region over 8 GiB passes `validate()` and the VM powers off about 55 ms after
start, before the firmware prints anything. That looked like a fixed limit. Under direct kernel boot
(`VZLinuxBootLoader`, as apple/container uses) the VM keeps running, and the guest says what is wrong:

```
pci 0000:00:07.0: BAR 4 [mem size 0x400000000 64bit]: can't assign; no space
vp_get_shm_region: bar shorter than cap offset+len
```

virtio-gpu then comes up without the host-visible region (`-host_visible` in its feature line), and
nothing reports an error.

The device tree gives the guest one 64-bit MMIO window of exactly 16 GiB. For every guest RAM size I
measured (all whole multiples of 2 GiB), it starts at the guest RAM size plus 2 GiB:

| Guest RAM | 64-bit window |
|---|---|
| 2 GiB | `0x1_0000_0000-0x4_ffff_ffff` |
| 16 GiB | `0x4_8000_0000-0x8_7fff_ffff` |
| 48 GiB | `0xc_8000_0000-0x10_7fff_ffff` |

The shared-memory region becomes BAR 4. A BAR's size is a power of two and it must start on a
multiple of its size, so a 9 GiB region becomes a 16 GiB BAR, which fits only when the window happens
to start on a 16 GiB boundary. An 8 GiB BAR always fits, which is why 8 GiB looked like the limit.

To check, I picked guest RAM sizes that move the window, and booted the same pairs on a 4K-page and a
16K-page build of one kernel (Linux 6.18.5 from apple/containerization's `config-arm64` at 0.54.0, plus
`CONFIG_DRM_VIRTIO_GPU`; the 16K build differs only in options that follow from the page size). The
guest's init printed `getpagesize()` first, 4096 and 16384. All nine pairs came out the same on both:

| Guest RAM | Region | 4K guest and 16K guest |
|---|---|---|
| 2 GiB | 4 GiB | maps, BAR 4 at `0x1_0000_0000` |
| 2 GiB | 8 GiB | maps, BAR 4 at `0x2_0000_0000` |
| 2 GiB | 9, 16, 32 GiB | BAR 4 can't assign |
| 14 GiB | 16 GiB | maps, BAR 4 at `0x4_0000_0000` |
| 16 GiB | 16 GiB | BAR 4 can't assign |
| 30 GiB | 16 GiB | maps, BAR 4 at `0x8_0000_0000` |
| 48 GiB | 16 GiB | BAR 4 can't assign |

Under EFI boot the 14 and 30 GiB cases still stop at 16 GiB.

Method: M5 Max, macOS 27.0.1, a direct-boot VM with a small initramfs that prints the device's BARs.
The tool and the console logs from these boots were not kept, so this section has no raw outputs in
`results/`; the numbers are the ones I recorded when I ran them (2026-11-17 and 2026-11-18). The
direct-boot test is not in this repo yet.

What follows for a user: size the region at 8 GiB, or choose guest RAM so the window starts on a
multiple of the region's size, and check the guest log for `+host_visible`. A device could do better
by having `validate()` reject a region the window can't hold.

## The stack on a 16K-page guest

On the M6 (32 GB, macOS 27.2.1) I made two copies of one Debian 13 disk that differ only in the
kernel package: `6.12.117+deb13-arm64` (4K pages) and `6.12.117+deb13-arm64-16k`. Nothing in this
repo had to change, because the guest side already rounds blob sizes and map offsets to the host's
16 KiB pages. On both:

- The metal-cpp and MLX checks pass (`poc/mtlcpp/check.sh 2`): the ABI tests, the refused escape
  attempts, the forged GPU address, a crashing guest program, and compute, conformance, Metal 4,
  textures, metallib and MLX output identical to native.
- llama.cpp 1.0.0 `test-backend-ops -b MTL0`: 19,266 of 19,266, the same passing tests as native.
- Greedy output identical to native for Qwen3-0.6B Q8_0 (64 tokens) and Qwen3-8B Q4_K_M (48 tokens).

Qwen3-8B Q4_K_M `llama-bench` (t/s, 3 repetitions), run back to back under the same conditions:

| | pp512 | tg128 |
|---|---|---|
| native, before | 873.6 ± 1.1 | 30.27 ± 0.08 |
| 16K guest | 859.5 ± 1.7 | 30.72 ± 0.09 |
| 4K guest | 861.2 ± 1.4 | 30.63 ± 0.07 |
| native, after | 858.9 ± 4.9 | 29.81 ± 0.02 |

The first 4K guest booted for this comparison crashed under ordinary host swap, 27 s after boot, with
two other VMs running and the host already swapping (the host monitor for that run wasn't kept): zeroed code at `virtnet_receive_done+0x0
[virtio_net]` (`stack/oops-4k-control-0059-excerpt.txt`). That is the next section's problem, not a
page-size difference in the stack; its greedy output for Qwen3-8B stops where the guest died. The
rerun, `4k2`, is the 4K row above.

Raw outputs: [results/2026-11-18-m6-pagesize/stack/](results/2026-11-18-m6-pagesize/stack/).
`check-*.log` are the checks, `greedy-*.txt` the greedy outputs, `bench-trio-*.md` the table above
(`bench-trio.sh` ran it), `control-4k.sh` the 4K rerun, and `console-*.log`/`host-*.log` the guest
consoles and host logs. The `test-backend-ops` outputs (5 MB each) are not included; their pass lists
were compared on the M6 and are identical.

## Under heavy host swap, only 4K guests have crashed

On the M6, Linux guests sometimes crash when the host is deep in swap, because kernel memory comes
back wrong: a module's code page reads as all zeros (`Oops - Undefined instruction` at
`<function>+0x0`, `Code: 00000000 00000000 ...`), a task's stack end is overwritten, or a kernel
pointer reads as NULL. It happens with no device of this repo attached
([poc-results.md](poc-results.md), the memtest section). A 7 GiB pattern check in guest userspace has
never found a bad page; only kernel memory has been hit.

An A/B with the two disks above, using the same harness with only the disk swapped:

- no GPU device, the same read workload, 12 GiB guest, 8 vCPUs;
- 16 GB of host memory held from before boot, and another 16 GB from 45 s after the guest is up,
  which pushed 11.7 to 18.1 GB to swap within 10 s in every run;
- 4 minutes per run, 12 rounds, with the order flipped each round.

| Guest | Runs that crashed |
|---|---|
| 4K (`6.12.117+deb13-arm64`) | 3 of 12 |
| 16K (`6.12.117+deb13-arm64-16k`) | 0 of 12 |

The three 4K crashes:

- Round 1: `Oops - Undefined instruction` at `try_fill_recv+0x0 [virtio_net]`, zeroed code, in
  softirq on the idle task.
- Round 3: `Kernel panic - not syncing: corrupted stack end detected inside scheduler`
  (systemd-timesyncd), the same panic as the earlier no-device run.
- Round 9: `Unable to handle kernel NULL pointer dereference`, `pc : 0x0`, `lr :
  __seccomp_filter+0xf8` (systemd-timesyncd): a call through a function pointer that read as zero.

The first two came within the same 20 s as the second hog's swap burst; the third more than two
minutes after it. Every memcheck pass that finished came back clean, in all 24 runs.

Caveats:

- 12 runs each is a small sample. 3 of 12 vs 0 of 12 is suggestive, not proof (Fisher's exact test,
  one-sided, p ≈ 0.11). [onexay/msl](https://github.com/onexay/msl) reports the same corruption with
  4 KiB guest pages and attributes it to Virtualization.framework's 4 KiB IPA granule path
  ([msl#42](https://github.com/onexay/msl/issues/42)); I haven't confirmed that mechanism.
- The 4K runs swapped a bit more: the second hog's burst was 15.1 to 18.1 GB vs 11.7 to 16.8 GB for
  16K. Two of the 4K crashes came with bursts of 16.6 and 16.8 GB, the same size as the largest bursts
  the 16K runs went through without crashing.
- The M5 Max (128 GB) never got deep into swap in these runs and never showed the crash.

[onexay/msl](https://github.com/onexay/msl) independently describes guest kernel memory corruption
with 4K guest pages under memory pressure on macOS 27 and runs 16K guests for that reason.

What I'd do today: use a 16K guest kernel where you can, and leave the host memory to spare. `kernel/`
still builds 4K kernels.

Raw outputs: [results/2026-11-18-m6-pagesize/swap-ab/](results/2026-11-18-m6-pagesize/swap-ab/).
`chain-pagesize.sh` ran the rounds and `memtest-k.sh` each run: an earlier version of the repo's
`scripts/memtest.sh` (from before the hardening moved guest logs out of the host's directory) that
boots the disk and EFI store named in `DISK` and `EFI`. They ran from a working copy on the M6. In each `ps-<page>-<round>/`, `meta.txt` records
the settings and, for a crashed run, when the fault was seen; `console.log` is the guest console,
`hostmon.log` the host's swap over time, and `memcheck.log` the userspace pattern check. Home-directory
paths in the host logs were replaced with `<repo>` and `~`.
