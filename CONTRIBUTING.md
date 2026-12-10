# Contributing to metal-virtio

Thank you for your interest in contributing to `metal-virtio`! This project
implements a `VZCustomVirtioDevice`-based `virtio-gpu` Metal compute device for
Linux VMs, `apple/container`, and Kubernetes pods on Apple Silicon (macOS 27+).

## Table of Contents

- [Code of Conduct](#code-of-conduct)
- [Security Vulnerabilities](#security-vulnerabilities)
- [How You Can Help](#how-you-can-help)
- [Development Setup](#development-setup)
- [Making Changes](#making-changes)
- [AI-Assisted and Agent Contributions](#ai-assisted-and-agent-contributions)
- [Pull Request Process](#pull-request-process)
- [License](#license)

## Code of Conduct

Participation in this project is governed by the [Code of Conduct](CODE_OF_CONDUCT.md).
By participating, you are expected to uphold it.

## Security Vulnerabilities

This device exposes host Metal compute to untrusted Linux guests. Anything that
lets a guest reach the host, another guest context, or more of the Mac than
[SECURITY.md](SECURITY.md) describes is a security vulnerability.

**Do not report security vulnerabilities in public issues or PRs.** Use GitHub
Security Advisories ("Report a vulnerability" on the Security tab) as described
in [SECURITY.md](SECURITY.md).

## How You Can Help

- **Hardware reports:** Running the quickstart on Macs other than the M5 Max and
  M6 (especially M1–M4) and filing an **It ran on my Mac** report is hugely
  helpful.
- **Bug reports:** Check existing issues first and use the **Bug** form with
  your Mac model, `sw_vers`, repo commit, patched `container --version`, guest
  kernel, and `gpu:` log lines.
- **Feature requests & ideas:** Use [GitHub Discussions](https://github.com/defilantech/metal-virtio/discussions)
  for open-ended design questions and the **Feature request** form for concrete
  proposals.
- **Pull requests:** Check open issues (especially `help wanted` and
  `good first issue`), comment before starting non-trivial work, and keep PRs
  focused.

## Development Setup

### Prerequisites

- **Apple Silicon Mac on macOS 27+** with Swift / Xcode 27 toolchain (for
  building `host/` and running VMs or patched `apple/container`)
- **`shellcheck`** (if editing `.sh` scripts)
- **Xcode Metal Toolchain** (`xcodebuild -downloadComponent MetalToolchain`) —
  needed only for `poc/mtlcpp/` and `poc/mlx/`, not for `host/` or `llama.cpp`

### Building and Checking Locally

```bash
# Build the host device and sandboxed executor
swift build --package-path host

# Run host unit tests (requires Xcode / XCTest)
swift test --package-path host

# Check shell scripts
shellcheck -S warning scripts/*.sh k8s/bench/*.sh poc/*.sh

# Verify apple/container patches apply cleanly and match host/ vendored files
git clone --depth 1 --branch 1.7.1 https://github.com/apple/container.git /tmp/container-check
git -C /tmp/container-check am "$PWD"/container/*.patch
scripts/check-vendored.sh /tmp/container-check
```

### Keeping `host/` and `container/*.patch` in Sync

`container/*.patch` vendors the device and executor files from `host/`
(`VirtioGPU.swift`, `MetalExecutor.swift`, `ExecutorProcess.swift`,
`Protocol.swift`, `Limits.swift`, `ExecIPC`, `MsgExec`, `MtlvExec`, and
`mvgpu-exec`). Whenever you modify any of those files in `host/`, add or update
a patch in `container/` and verify parity with `scripts/check-vendored.sh` — CI
enforces this on every pull request.

### Security Bar for Device and Executor Changes

Read [SECURITY.md](SECURITY.md) before changing anything in `host/`,
`poc/mtlcpp/gen/`, or `container/`. In particular:

- Copy each guest request once and parse only the private copy.
- Validate every guest-chosen integer, offset, size, index, and handle before
  arithmetic (Swift traps on overflow) and before calling Metal (release Metal
  does not range-check arguments).
- Keep all guest Metal execution inside per-context sandboxed `mvgpu-exec`
  processes; never weaken the Seatbelt profile or allow cross-context access.
- Add tests that fail if the check is removed.

## Making Changes

### Branching

Branch off `main` with a descriptive name (`feat/...`, `fix/...`, `docs/...`,
`chore/...`).

### Conventional Commits

We use [Conventional Commits](https://www.conventionalcommits.org/) to drive
automated changelogs and releases via `release-please`:

```text
<type>(<scope>): <subject>

<body>

<footer>
```

Common types:
- `feat:` — new user-facing capability (bumps minor version pre-1.0)
- `fix:` — bug fix (bumps patch version)
- `perf:` — performance improvement
- `docs:` — documentation changes
- `ci:`, `chore:`, `test:`, `refactor:`, `build:` — maintenance (hidden from changelog)

### Developer Certificate of Origin (DCO)

Every commit in a pull request must include a `Signed-off-by` line certifying
that you have the right to submit the code under this project's license
([developercertificate.org](https://developercertificate.org/)):

```bash
git commit -s -m "fix(device): validate shared-memory region before boot"
```

If you forgot `-s` on existing commits:

```bash
git rebase -i main --signoff
```

## AI-Assisted and Agent Contributions

We welcome thoughtful use of AI coding tools and hold AI-assisted contributions
to the same standard as any other PR: **human accountability**, not where the
code came from.

If any part of your contribution (code, tests, commit messages, PR text) was
generated or substantially assisted by an AI tool:

**A human is accountable.**

- A human signs off every commit with the DCO (`git commit -s`). The sign-off
  means a person takes responsibility for understanding, testing, and
  maintaining the change, however it was produced. Bot-only sign-offs are not
  accepted.
- A human, not an agent, owns the review conversation. Replies to review
  feedback come from you, not from an autonomous agent posting on your behalf.

**Disclose the assistance.**

- State in the PR description which tool was used, what it generated, and what
  you verified before submitting. One line is enough, for example:
  `Assisted-by: <tool> (drafted unit tests; I reviewed and ran swift test)`.
- Put the disclosure in the PR body, not in commit messages. Keep commit
  messages free of AI co-author or attribution trailers.

**Same bar as any other PR.**

- Tests must exercise real behavior and fail if the fix is reverted.
- Keep the diff tightly scoped to the issue: no unrelated edits or unverified
  claims.
- For hardware numbers or benchmarks, never fabricate measurements — report
  only what you actually ran, with your Mac model and OS build.

**Unsolicited and drive-by PRs.**

- We may close unsolicited AI-generated PRs that were not preceded by an issue
  or discussion, especially low-effort ones targeting `good first issue`.
  Comment on an issue first so a maintainer can confirm it is a good fit and
  not already in progress.

## Pull Request Process

Every pull request targeting `main` runs the following required checks:

- **`Developer Certificate of Origin`** (`dco.yml`) — every commit has a valid `Signed-off-by`
- **`lint`** (`ci.yml`) — `actionlint` on `.github/workflows/*.yml` and `shellcheck -S warning` on `.sh` scripts
- **`container-patches`** (`ci.yml`) — clean `git am` of `container/*.patch` onto `apple/container 1.7.1` + `scripts/check-vendored.sh`
- **`llama-guest`** (`ci.yml`) — applies `poc/llama.cpp-mtlv.patch` and builds `llama-server` on `linux/arm64`
- **`host-swift`** (`ci.yml`) — builds `host/` on macOS 27 (`xcode-27`)

PRs are reviewed by a maintainer ([MAINTAINERS.md](MAINTAINERS.md)) and
squash-merged into `main` using the PR title as the commit subject (so keep the
PR title in Conventional Commits format).

## License

By contributing to `metal-virtio`, you agree that your contributions will be
licensed under the [Apache License 2.0](LICENSE).
