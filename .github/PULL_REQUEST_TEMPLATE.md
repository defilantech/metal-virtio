## What

<!-- Brief description of the change -->

## Why

<!-- Why is this change needed? Link to issue if applicable -->

Fixes #

## How

<!-- How was this implemented? Any design or security decisions worth noting? -->

## Verification

<!-- What you ran (e.g., `swift build --package-path host`, host tests, `scripts/check-vendored.sh`, container or VM runs) -->

## Checklist

- [ ] Tests added/updated
- [ ] `swift build --package-path host` passes (if `host/` changed)
- [ ] `container/*.patch` synced and `scripts/check-vendored.sh` passes (if device or executor code changed)
- [ ] `shellcheck -S warning` passes on modified `.sh` scripts
- [ ] Commit messages follow [Conventional Commits](https://www.conventionalcommits.org/)
- [ ] All commits are signed off (`git commit -s`) per [DCO](https://developercertificate.org/)
- [ ] AI assistance (if any) is disclosed above, per [CONTRIBUTING.md](CONTRIBUTING.md#ai-assisted-and-agent-contributions)
- [ ] Documentation updated (if user-facing or security-relevant change)
