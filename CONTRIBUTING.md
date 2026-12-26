# Contributing to CellDock

Thank you for your interest in contributing to CellDock.

## Prerequisites

- macOS 14 or later
- Xcode / Command Line Tools with Swift 6 (`Package.swift` requires Swift tools 6.0)
- Python 3 (used by `scripts/check_localizations.py`)
- Go matching `ThirdParty/vowifi-go/go.mod` (only needed when changing the VoWiFi runtime)

## Running Tests Locally

Most of CellDock's core logic—including AT/PDU parsing, call state, local call API,
SMS forwarding signing, SOCKS5 relay, C modem/audio/eUICC bridges, and localization
consistency—can be tested without a physical cellular module:

```sh
./scripts/run_tests.sh
```

To verify that all SwiftPM executables compile (without requiring a code-signing
certificate):

```sh
swift build --disable-sandbox -Xswiftc -disable-sandbox
```

If your changes touch `ThirdParty/vowifi-go`:

```sh
cd ThirdParty/vowifi-go
GOWORK=off go vet -mod=vendor ./...
GOWORK=off go test -mod=vendor -count=1 ./...
```

## Running the App Bundle Locally

`./script/build_and_run.sh` builds, signs, and launches `dist/CellDock.app`. Because
the app verifies code-signing identity for Keychain continuity and the privileged
network helper (see [docs/PRIVILEGED_HELPER_SECURITY.md](docs/PRIVILEGED_HELPER_SECURITY.md)),
signed app bundles require a certificate-backed signing identity (`Apple Development`
or `CELLDOCK_CODESIGN_IDENTITY`) rather than ad-hoc signing.

## Localization

CellDock ships with four languages under `Resources/Localization/`:

- `zh-Hans.lproj`
- `en.lproj`
- `ja.lproj`
- `fr.lproj`

When adding or changing user-facing strings, update all four `Localizable.strings`
files and verify them with:

```sh
./scripts/check_localizations.py
```

## Pull Request Guidelines

- Keep pull requests focused on a single bug fix or feature.
- Add or update self-tests under `Tests/` when changing parsing, protocol, storage,
  or state logic, and ensure `./scripts/run_tests.sh` passes before opening a PR.
- For hardware-dependent changes (USB discovery, AT commands, UAC/injected voice,
  eSIM, or VoWiFi), note in the PR description whether the change was tested on a
  physical module (include module model, USB VID:PID, and firmware version) or only
  via offline self-tests.
- Never commit personal tokens, SIM identifiers (ICCID/IMSI/phone numbers), or local
  signing certificates.

## License

By contributing to CellDock, you agree that your contributions will be licensed under
the project's [non-commercial license](LICENSE). Third-party components retain their
respective licenses as documented in [docs/THIRD_PARTY_NOTICES.md](docs/THIRD_PARTY_NOTICES.md).
