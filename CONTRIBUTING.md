# Contributing

Issues in French or English are welcome. This repository is public: never post organization names, email addresses,
tenant, subscription, user or group identifiers, tokens, justifications or ticket numbers, in text or in screenshots.
Report a vulnerability privately: see [SECURITY.md](SECURITY.md).

## How work is tracked

- The [project board](https://github.com/users/vincentlauriat/projects/4) shows what is planned, in progress and to be
  checked on a device.
- **Issues** hold the work; an `epic` issue lists the steps of a larger theme.
- **Milestones** group issues by theme. The [roadmap](ROADMAP.md) keeps the audit and what was done.
- **Labels** give the area (`mac`, `iphone`, `core`, `sync`, `ci`) and the priority (`P0` to `P2`).

## Making a change

1. Branch from `main` (`feat/…`, `fix/…`, `docs/…`, `chore/…`). Nothing is pushed directly to `main`.
2. Build and test: see [Build, tests and CI](README.md#12-build-tests-and-ci). `AzPim.xcodeproj` is generated: change
   `project.yml`, then run `xcodegen generate`.
3. Every user-facing string needs its French translation: run `python3 Scripts/check-localizations.py`.
4. Use [Conventional Commits](https://www.conventionalcommits.org), in English.
5. Open a pull request with `Closes #<issue>`: merging it closes the issue.
6. CI must be green. Pull requests are squash-merged.

No Azure tenant is needed: the tests use fakes and the iPhone app has a demo mode. CI is pinned to Xcode 16.4, so code
that only a newer Swift accepts fails there. Signing, notarization and App Store uploads run locally, never in CI.
