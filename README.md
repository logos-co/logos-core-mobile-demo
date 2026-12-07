# logos-core-mobile-demo

**A demonstration repository by Logos Core Team — not a supported product.**

This repository packages:
1. **Android Demo App** (`demo/android/`, `nix/demo-android.nix`): an Android APK (both `x86_64` and `arm64-v8a`) embedding `liblogos_runtime.so` (`logos-core-nim v0.6.0`) and five `direct_static` modules (`demo_module`, `storage_module`, `delivery_module`, `rln_module`, `openmetrics_module`) under a real Capability Authority policy and built-in orchestrator (`builtin_orchestrator: true`), built purely from pinned `logos-sdk-common` Android SDK/NDK tools (no Gradle).
2. **iOS Demo App** (`demo/ios/`, `nix/demo-ios.nix`): a Swift UIKit app embedding `LogosRuntime.framework` and the same five `direct_static` modules for both `iphoneos` (`arm64`) and `iphonesimulator` (`arm64`), audited with `mobile-audit` and full G106 isolation checks.
3. **Desktop Remote-Node Companion** (`remote/`, `nix/remote.nix`): pairing, launcher, and automated end-to-end verification tools for remote operation between an in-process mobile Runtime (`-d:lcnDirectStaticOnly` / `InProcessRemote`, `G125 (b)`) and a desktop `logosd` node over `logos.remote.tls-tcp`, with optional OS sandbox confinement (`--sandbox`: `placement: "sandbox"` + `logos-core-nim.permission-profile.v2`).

## Prerequisites

- **Nix** with flakes enabled (`x86_64-linux` for Android builds/emulator and desktop remote tools; `aarch64-darwin` for iOS builds/simulator and desktop remote tools).
- **Android emulator acceptance (`demo-android`)**: `x86_64-linux` host with `/dev/kvm`.
- **iOS build & simulator acceptance (`build-ios-demo`)**: `aarch64-darwin` Mac with Xcode and an installed iOS Simulator runtime (`DEVELOPER_DIR` unset).

## Android Demo (`x86_64-linux`)

Build and audit the Android APKs (`x86_64` and `arm64-v8a`), checking `mobile-audit`, zero `dlopen`/`dlsym`/`OPENSSL_memory_*` leaks, G106 isolation across all 6 `.so` libraries, 16 KiB `zipalign -P 16 4`, and `apksigner verify`:

```sh
nix build .#demo-android-x86_64
nix build .#demo-android-arm64
```

Run the full API 35 KVM emulator acceptance suite (beside a host desktop `logosd` peer over `10.0.2.2`, including 60 s background/resume, host-stop resilience, 10× clean `_exit(0)` shutdowns, and 10× `am force-stop` kill tests):

```sh
nix run .#demo-android -- build/demo-android
```

## iOS Demo (`aarch64-darwin`)

Build all 6 audited libraries for `iphoneos` (`arm64`) and `iphonesimulator` (`arm64`), assemble `DemoApp.app`, and run the full simulator acceptance suite on a throwaway iOS Simulator:

```sh
env -u DEVELOPER_DIR nix run .#build-ios-demo -- build/demo-ios
```

To build only the pure-Nix iOS kit (generated static tables, headers, and app sources):

```sh
nix build .#demo-ios-kit
```

## Desktop Remote-Node Companion (`x86_64-linux`, `aarch64-darwin`)

Uses `logos-core-nim v0.6.0`'s in-process `logos.remote.tls-tcp` transport (`G125 (b)`): mutually enrolled P-256 credentials (`0600`), `lcn.rch_snapshot` trust files (`0600`), canonical lowercase UUIDv4 `runtime_instance_id`s, and `capability-authority` policies on both desktop and mobile.

### Launch a Paired Desktop Remote Node

```sh
# Default process placement:
nix run .#desktop-remote-node -- --dir build/remote-pair --port 19443

# With OS-enforced sandbox placement (`placement: "sandbox"` + `permission-profile.v2`):
nix run .#desktop-remote-node -- --dir build/remote-pair-sb --port 19443 --sandbox

# With separate `logos_keyholder` TLS signing process:
nix run .#desktop-remote-node -- --dir build/remote-pair-kh --port 19443 --key-holder
```

This generates (or reuses) the pairing bundle under `--dir`:
- `pair.json`: Runtime IDs, endpoint, provider ID, and artifact paths
- `desktop-trust.cbor` & `mobile-trust.cbor` (`0600`): mutual `lcn.rch_snapshot` trust files
- `desktop/daemon-config.cbor`, `desktop/policy.cbor`, `desktop/keyholder.json`
- `mobile/key.p8` (`0600`), `mobile/cert.der`, `mobile/remote-app-config.cbor` (`logos-core-nim.app-config.v1` with `remote.in_process`)

Connecting from mobile:
- **Android (emulator or USB):** forward the desktop port with `adb reverse tcp:19443 tcp:19443` and connect the mobile runtime to `127.0.0.1:19443`.
- **iOS Simulator:** shares host loopback directly — connect to `127.0.0.1:19443`.

### Run Automated End-to-End Remote Verification

Launches a live desktop `logosd` remote node, boots `remote-client-smoke` (compiled with `-d:lcnDirectStaticOnly` / `InProcessRemote`), performs `connect_remote` -> `list_modules` -> `establish_route` -> `materialize_route` -> live `openmetrics_module.get_info` call over `logos.remote.tls-tcp`, tears down cleanly, and prints `REMOTE_E2E_OK`:

```sh
# Process placement:
nix run .#remote-e2e

# OS-sandboxed desktop provider (`placement: "sandbox"` + `permission-profile.v2`):
nix run .#remote-e2e -- --sandbox

# With `logos_keyholder` signing process:
nix run .#remote-e2e -- --key-holder
```

## Layout

- `flake.nix`: pinned GitHub inputs and packages/apps for Linux (`x86_64-linux`) and macOS (`aarch64-darwin`).
- `demo/`: M2.7 mobile demo sources (`demo_*.nim`, `demo_host.{h,c}`, `android/`, `ios/`, `run-demo-{android,ios}.sh`).
- `remote/`: desktop remote-node companion (`gen_remote_pair.nim`, `mobile_remote_config.nim`, `remote_client_smoke.nim`, `run-desktop-node.sh`, `run-remote-e2e.sh`).
- `nix/`: modular Nix definitions (`demo-common.nix`, `demo-android.nix`, `demo-ios.nix`, `remote.nix`).
