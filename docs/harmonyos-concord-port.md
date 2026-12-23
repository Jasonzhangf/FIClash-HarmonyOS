# HarmonyOS port on the Concord core

The 0.8.93 port ran mihomo as a Go library loaded through an ArkTS NAPI bridge. From 0.9.x the core
is Concord, a Rust workspace that carries both the proxy engine and the Tailscale mesh, so the port
targets Concord instead of the Go core.

Goal: Tailscale networking and proxying run together on HarmonyOS, built from the 0.9.6 line.

## Established facts

- `concord-platform` and `concord-common` compile for `aarch64-unknown-linux-ohos` with
  `cargo +nightly build -Zbuild-std`, because rustup ships no prebuilt std for a tier-3 target.
- The HarmonyOS Rust target reports `target_os = "linux"` and `target_env = "ohos"`. Every existing
  `cfg(target_os = "linux")` therefore matches HarmonyOS and must be narrowed to
  `all(target_os = "linux", not(target_env = "ohos"))`.
- A HarmonyOS VPN extension owns the interface and hands the app a descriptor, as on Android.
  Concord's `crates/tun` selects that inherited-descriptor device for `target_os = "android"` and
  `target_env = "ohos"`.
- `vendor/tun-rs` already keeps HarmonyOS out of its Linux device construction, so the Linux-only
  device APIs are unavailable there.
- `crates/tsnet/build_plan.rs` maps `ohos`/`aarch64` to `GOOS=linux GOARCH=arm64` with
  `c_target = aarch64-linux-ohos`. Go has no `ohos` GOOS, so the target is Linux and the SDK clang
  supplies the HarmonyOS triple; Go produces a `c-archive` and the SDK clang links it.
- The HarmonyOS Flutter fork publishes up to `oh-3.44.9-release`; the OHOS branch lowers the
  `pubspec.yaml` Flutter floor to `>=3.44.9` so the fork can build.
- The mobile cdylib (`bins/android`, named `concord`) builds for `aarch64-unknown-linux-ohos` and
  exports `concord_start`, `concord_set_platform_host`, `concord_adopt_fd`, `concord_init_dart_api`,
  `concord_open`, `concord_open_callback`, `concord_send` and `concord_close`. It needs
  `libc++_shared.so`; the HAP bundles it.
- BoringSSL is built with the C++ toolchain and asks for `-lstdc++` on Unix; HarmonyOS ships
  `libc++`. `BORING_BSSL_RUST_CPPLIB=c++` selects it, and the linker needs
  `-L$OHOS_NATIVE/llvm/lib/aarch64-linux-ohos`.
- The HarmonyOS Flutter fork's `widgets.dart` exports `TextSelectionHandleType` from `rendering.dart`
  only, so files that name `ScrollCacheExtent` import `package:flutter/rendering.dart` directly.
  Its Dart 3.12 has no `InterfaceAddress` in `dart:io`, so the network test fakes `InternetAddress`.
- The fork's `GlobalMaterialLocalizations.delegates` is gone; the generated localizations list the
  three delegates individually.
- HarmonyOS builds Tailscale as `GOOS=linux GOARCH=arm64`, but the app sandbox denies `AF_NETLINK`.
  The netlink route monitor, the interface getter and the socket-mark paths are therefore excluded
  on `ohos` in the vendored Tailscale (`concord/vendor/PATCHES.md`). The interface getter reads the
  net connection NDK API (`OH_NetConn_GetAllNets`, `OH_NetConn_GetConnectionProperties`,
  `OH_NetConn_GetDefaultNet`), and the netns control path calls the protect hook, as on Android.
  The library links `libnet_connection.so`.
- `mio`'s nanosecond `epoll_pwait2` timed wait is limited to Linux without `ohos` (and Android):
  the HarmonyOS seccomp policy can kill a process for a syscall the platform does not expose, so
  timed waits use `epoll_wait`.
- HarmonyOS VPN routes exclude the Huawei HTTPDNS address ranges
  (`ohos/entry/src/main/ets/vpn/vpn_config.ts`), so the browser's HTTPDNS bootstrap reaches its edge
  servers outside the tunnel.
- In the default and reject-list modes the VPN blocks the app's own bundle through
  `blockedApplications`, so the core's sockets already leave the tunnel. The platform host's protect
  hook therefore returns success without calling `VpnConnection.protect`; see "Problems and root
  causes" below.

## Toolchain

```bash
export OHOS_SDK="$DEVECO_SDK/default/openharmony"  # the HarmonyOS native SDK
export OHOS_NATIVE=$OHOS_SDK/native
export PATH="$OHOS_NATIVE/llvm/bin:$PATH"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=$OHOS_NATIVE/llvm/bin/aarch64-unknown-linux-ohos-clang
export CC_aarch64_unknown_linux_ohos=$OHOS_NATIVE/llvm/bin/aarch64-unknown-linux-ohos-clang
export AR_aarch64_unknown_linux_ohos=$OHOS_NATIVE/llvm/bin/llvm-ar
export RUSTFLAGS="-C link-arg=--sysroot=$OHOS_NATIVE/sysroot"
```

A stock Go toolchain works: Go produces a `c-archive` for `GOOS=linux GOARCH=arm64` and the SDK's
`aarch64-unknown-linux-ohos-clang` links it into `libconcord_tsnet.so`. The patched Go toolchain from
0.8.93 is not needed. `go.mod` names the toolchain; an OHOS build with another Go version warns
instead of failing.

`flutter test` and desktop builds run the setup hook, which builds Concord for the host and needs the Go
release named in `concord/crates/tsnet/go/go.mod` on PATH; without it the hook reports
`Building native assets failed`. The OHOS Flutter fork reports its target as Linux to native-asset hooks, so
the hooks skip OHOS: the Core, the Tailscale library and `librust_api.so` are built for
`aarch64-unknown-linux-ohos` and placed in `ohos/entry/libs/arm64-v8a/` before the HAP build. Rebuilding
`librust_api` needs `LIBCLANG_PATH` pointing at the SDK's `llvm/lib` (rquickjs runs bindgen on OHOS).

## Flutter embedding compatibility

The fork's `OhosAutoFillHelper.ets` calls `autoFillManager.requestAutoFill`, `ViewData`,
`AutoFillType`, `FillRequest`, `AutoFillCallback`, `FillFailureResult`, `SaveRequest` and
`AutoFillTriggerType`, which the OpenHarmony SDK does not export (only `requestAutoSave(context,
callback?)` exists). `flutter build hap` copies the cached embedding HARs into `ohos/har`, so patch
the fork's cache, not the project copy:

```bash
scripts/ohos/patch_flutter_har_autofill.sh "$FLUTTER_ROOT"
```

The script rewrites the helper to local interfaces, stubs the fill request with `onFailure(-1)`,
uses the two-argument save call, patches the fork's embedding source as well, and drops the
extracted `ohos/oh_modules/@ohos+flutter_ohos*` copy so the next `ohpm install` re-extracts the
patched HAR. It is idempotent. Run it after a Flutter cache refresh; autofill fill requests do not
work on this SDK.

## Host implementation (0.9.6)

The host keeps one Concord core in the Flutter app process. The Dart isolate talks to it through
its FFI session; the ArkTS service plugin opens a second callback session for engine, TUN and usage
control. The VPN extension owns the TUN and never runs the core.

- `ohos/entry/src/main/cpp/bridge.cpp` loads `libconcord.so`, sets `CONCORD_TSNET_LIB` to the sibling
  `libconcord_tsnet.so`, calls `concord_start`, installs the platform host with
  `concord_set_platform_host` and opens callback sessions with `concord_open_callback`. It exports
  the service frame send/receive, `concord_adopt_fd`/`close`, the VPN host socket, TUN descriptor
  passing and the `protect` request/reply relay. The uid and package resolvers are stubs that return
  `-1` and `0`.
- The app process listens on `${filesDir}/flclash-vpn.sock`. Frames are a four-byte big-endian
  length followed by a JSON body. The TUN descriptor and each `protect` descriptor travel as
  `SCM_RIGHTS` ancillary data. Host events are `{"type":"tun","fd":N}`, `{"type":"status",...}`,
  `{"type":"failed","message":...}` and `{"type":"lost"}`.
- The service starts the extension with a `Want` for `com.follow.clash` / `FlClashVpnAbility` and
  parameters `socketPath` and `optionsJson`. The extension creates the VPN connection with
  `vpnExtension.createVpnConnection(context)` and `VpnConnection.create(config)`, calls
  `protectProcessNet`, passes the TUN descriptor back, and keeps a protect pump for the host's
  protect relay. The host's `HostProtect` returns true without sending a protect request, so the
  core's sockets are not passed to `VpnConnection.protect`. The link is `172.19.0.1/30` with DNS
  `172.19.0.2` (IPv6 `fdfe:dcba:9876::1/126` and `fdfe:dcba:9876::2`); the core's `tun.start` is
  given DNS `0.0.0.0`.
- `com.follow.clash/service` implements the 0.9.6 `ServiceStateMachine` protocol: `init`, `session`,
  `syncState`, `start`, `cancel`, `restart`, `restore`, `stop`, `rollback`, `claim`, `take`, `pause`,
  `resume`, `setUsageRecording`, `collectUsage`, `listUsage`, `readUsage`, `dropUsage` and
  `clearUsage`. The observation event channel is `com.follow.clash/service/observation`; the service
  reports `stopped` and `usageKept` on the method channel.
- The ArkTS RPC session sends `core.hello` before any other request, because Concord requires it to
  be the first call on a connection. It then uses the same JSON-RPC methods as the Dart core client.
- `com.follow.clash/app` implements the 0.9.6 app contract, including `getDeviceInfo`,
  `getDeviceNames`, `watchNetwork` with the `networkChanged` callback, `initShortcuts`,
  `updateExcludeFromRecents`, `tip`, `extractAsset`, `isBootRestoreEnabled`/`setBootRestore`,
  downloads (`enqueueDownload`, `queryDownload`, `clearDownloads`), package queries and clipboard.
  Android-only operations return their inert values instead of `notImplemented`: package lists are
  empty because `getAllBundleInfo` needs a privileged permission, `getPackageLabel` returns the
  package name and `getPackageIcon` returns null, root and certificate operations return false/null,
  and install/open-settings are no-ops. Boot restore only stores the preference; there is no boot
  trigger. The manifest does not request `MANAGE_VPN`, which is a `system_basic` permission.
- `miguelruivo.flutter.plugins.filepicker` now serves `android_file_picker` 2.3.0: the type-name
  methods (`any`, `custom`, `image`, `video`, `audio`, `media`) return maps with `path`, `name`,
  `size` and `uri`; `dir` returns a path; `save` returns a path; the status event channel is
  `miguelruivo.flutter.plugins.filepickerevent`. The older `pickForFlClash`/`readForFlClash` handlers
  remain for compatibility. Save uses the file name and bytes; the MIME `fileType` filter is not
  applied. The unused lost-data, save-stream and SAF-grant methods are not implemented.
- `com.follow.clash/wifi_ssid` is a host plugin: `getSsid` returns null, and
  `checkPermission`/`requestPermission` return granted (`0`). The old `wifi_ssid` HAR is no longer a
  dependency.

### Building the HAP

```bash
PATH="$DEVECO_SDK/tools/ohpm/bin:$DEVECO_SDK/tools/hvigor/bin:$PATH" \
  "$FLUTTER_ROOT/bin/flutter" build hap --debug --target-platform ohos-arm64 --no-pub
```

The `sqlite3` native-asset hook also reads the OHOS target as Linux and tries to compile
`third_party/sqlite3/sqlite3.c` with the host compiler. The HAP carries the prebuilt
`libsqlite3.so` in `ohos/entry/libs/arm64-v8a`, so patch the hook after a pub-cache refresh:

```bash
scripts/ohos/patch_sqlite3_hook_ohos.sh
```

The patched OHOS branch registers a `DynamicLoadingSystem('libsqlite3.so')` code asset for
`package:sqlite3/src/ffi/libsqlite3.g.dart`, which populates
`resources/rawfile/flutter_assets/NativeAssetsManifest.json`. An earlier patch that skipped the
hook produced an empty manifest and crashed at startup with `No available native assets` /
`Couldn't resolve native function 'sqlite3_initialize'`.

The HAP lands at `ohos/entry/build/default/outputs/default/entry-default-signed.hap`. The debug HAP
contains only `libs/arm64-v8a/{libentry,libconcord,libconcord_tsnet,libflutter,librust_api,libsqlite3,libc++_shared}.so`;
the old `libFlClashCore.so`, `libclash.so`, `libs/arm64/` and the `FlClashCore` asset are gone.
`ohos/har` needs `flutter.har`, `flutter_native_arm64_v8a.har` and `integration_test.har`; the old
`proxy`, `wifi_ssid`, `window_ext`, `setup` and `rust_api` HARs are no longer dependencies and are
not packaged.

### integration_test and the OHOS build

`pubspec.yaml` keeps `integration_test` as a Flutter SDK dev dependency, and the Flutter tool treats
it as an OHOS plugin: it adds the fork's `packages/integration_test/ohos` module to
`ohos/build-profile.json5` and overrides it to the SDK source before `assembleHap`. That module has
no `src/main/module.json` for the SDK 24 merge, so entry's `integration_test` import fails to resolve
once the module is removed. The OHOS build therefore keeps the app independent of the dev dependency
without removing the tests:

1. Ensure `ohos/har/integration_test.har` exists (a first build with the plugin present produces it
   before failing at entry).
2. Remove `integration_test` from the `ohos` list in the generated `.flutter-plugins-dependencies`
   (gitignored), so the tool leaves the module and its override alone.
3. Delete `ohos/entry/oh-package-lock.json5` and run `ohpm install` in `ohos/entry`; the entry
   `integration_test` dependency then resolves to `../har/integration_test.har`.
4. Run the build above.

`flutter pub get` regenerates `.flutter-plugins-dependencies`, so repeat steps 2 and 3 after a
dependency refresh. The integration test package itself is unchanged.

## Problems and root causes

Each item is a failure seen during device bring-up and its cause. A fixed item names the change that
removed it; an open item says so. Paths are repository-relative.

### Tailscale: `netlinkrib: permission denied`

Symptom: tsnet logged `netlinkrib: permission denied` and Tailscale did not connect.

Cause: HarmonyOS builds as `GOOS=linux`, so the vendored Tailscale selected its Linux netlink path,
but the app sandbox denies `AF_NETLINK`. The netlink route monitor, the interface getter and the
socket-mark path are all unavailable.

Fix: `concord/crates/tsnet/go/protect_ohos.go` registers the OHOS interface getter and the netns
protect hook; `concord/vendor/tailscale/net/netmon/interfaces_ohos.go` and
`concord/vendor/tailscale/net/netns/netns_ohos.go` are selected by the `ohos` build tag, and the
Linux netlink files exclude `ohos`. The interface getter reads `OH_NetConn_GetAllNets`,
`OH_NetConn_GetConnectionProperties` and `OH_NetConn_GetDefaultNet`, adds loopback and reports the
default-route interface. `concord/crates/tsnet/build.rs` links `libnet_connection.so`;
`concord/crates/tsnet/build_plan.rs` maps `ohos`/`aarch64` to `GOOS=linux GOARCH=arm64` with
`c_target = aarch64-linux-ohos`, and the build produces a `c-archive` that the SDK clang links. A
stock Go toolchain is sufficient.

Why it works now: the NDK path returns interfaces and the default route without netlink, so
Tailscale can connect. Why it failed before: netlink denial left no usable interface list, so the
mesh could not start.

### Tailscale library SHA check

Symptom: loading the core failed with `the Tailscale library ... failed verification: its SHA-256
is ..., this Concord was built for ...`.

Cause: a release build pins the SHA-256 of the `libconcord_tsnet.so` it ships. The HAP packaging
strips or rewrites the library's bytes, so the packaged file no longer matches the build-time pin.

Fix: `build_plan::pins` in `concord/crates/tsnet/build_plan.rs` excludes `android` and `ohos`; the
OHOS build leaves `CONCORD_TSNET_SHA256` empty, and the loader reads an empty pin as no pin
(`concord/crates/tsnet/src/stage.rs`). The library is inside the signed HAP, so it cannot be swapped
beside the core.

Why it works now: the OHOS core carries no pin and accepts the packaged library. Why it failed
before: the pin named the pre-packaging bytes.

### FDSAN crash in the VPN extension

Symptom: the extension aborted with `MUSL-FDSAN: attempted to close fd ... owned by FILE*`.

Cause: the app sent each socket to the extension as an `SCM_RIGHTS` descriptor. The extension's
native `ReplyProtect` and `CloseVpnConnection` closed descriptors that the ArkTS side also owned and
closed, so a second close hit a descriptor the C runtime had already reused for a `FILE*`.

Fix: `ohos/entry/src/main/cpp/bridge.cpp` no longer closes those descriptors in `ReplyProtect` or
`CloseVpnConnection`; the extension's protect pump owns the received descriptor and closes it with
`nativeBridge.closeFd` after the protect call.

Why it works now: one owner per descriptor. Why it failed before: the second close hit a reused
descriptor. The protect path is now idle because the core does not request protects (next item); the
ownership rule still applies if it is re-enabled.

### `VpnConnection.protect(fd)` drops the core's outbound traffic

Symptom: after the core's outbound sockets called `VpnConnection.protect(fd)`, every dial timed out
and accepted connections reset. The mixed port could not pass traffic.

Cause: in the default mode the app process is already excluded from the VPN by `blockedApplications`,
so its sockets already leave the tunnel. Calling `protect` on a socket of an excluded app makes the
system drop its traffic; the comment in `HostProtect` records the observed timeouts and resets.

Fix: `HostProtect` in `ohos/entry/src/main/cpp/bridge.cpp` returns true without sending a protect
request. The core's sockets rely on the application list (`blockedApplications: [bundleName]` in the
default and reject-list modes) to leave the tunnel. The extension still calls `protectProcessNet`
after create and keeps its protect pump, but the core no longer asks it to protect individual
sockets.

Why it works now: core outbound sockets are not marked in a way the system drops, so the mixed port
can pass traffic. Why it failed before: the protect call itself cut the core off.

### VPN start fails with 2203002

Symptom: after replacing the HAP, starting the VPN failed with `2203002 VPN exist already, please
execute destroy first`.

Cause: the old VPN connection survived the install or replacement, so the new extension's `create`
found an existing connection.

Fix: `FlClashVpnAbility.onCreate` destroys the connection when `create` fails, reports the failure
and throws, so the next toggle creates a clean connection. The extension declares `VPN_ID_KEY` and
`VPN_EXISTS_CODE`, but no stored-id destroy-and-retry is wired yet; recovery is on the next start.

Why it works now: the failed attempt removes the stale connection. Why it failed before: nothing
destroyed the stale connection, so every attempt returned 2203002.

### Core frozen in the background

Symptom: the log showed `Freeze pid ... success`; the VPN extension process stayed alive, but the
core in the Flutter app process stopped forwarding TUN traffic while the app was in the background.
Switching back to the foreground resumed traffic.

Cause: HarmonyOS freezes a backgrounded app process, and the core runs in that process. The
extension process alone does not keep the core scheduled. This differs from the reference
FlClash-HarmonyOS design, which runs the core in the VPN extension process.

Fix: `ohos/entry/src/main/ets/plugins/service_runtime.ets` starts a continuous task with
`backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], agent)` while the VPN runs
and stops it on VPN stop. It publishes a `LIVE_VIEW` notification every 4 minutes with a cycling
progress value so the task is not cancelled at the 10-minute limit. The manifest requests
`KEEP_BACKGROUND_RUNNING`.

Why it works now: the app process stays scheduled while the VPN is up, so the core keeps consuming
the TUN. Why it failed before: the frozen process stopped reading the TUN.

### Application lists are mutually exclusive

Symptom: passing both lists made the VPN configuration invalid; separately, the earlier split-tunnel
allowlist left the VPN without the apps' resolving network.

Cause: OHOS `VpnConfig` accepts either `trustedApplications` or `blockedApplications`; passing both
is rejected. The ArkClash VPN implementation's comment records this constraint.

Fix: `resolveOhosVpnApplicationLists` in `ohos/entry/src/main/ets/vpn/vpn_config.ts` returns exactly
one list. With access control off it returns `blockedApplications: [bundleName]`; `acceptSelected`
returns `trustedApplications` with the accept list plus the app; `rejectList` returns
`blockedApplications` with the reject list plus the app. `FlClashVpnAbility` assigns only the field
that is defined.

Why it works now: one valid list per mode, and the default full-system VPN is assigned as the apps'
resolving network so the advertised DNS reaches the apps. Why it failed before: both lists made the
config invalid, and the earlier split-tunnel allowlist kept DNS from propagating.

### DNS address inside the fake-IP pool

Symptom: browser lookups stalled or failed, and DNS did not reach the core reliably.

Cause: the VPN advertised DNS `198.18.0.2`, which lies in the default fake-IP range `198.18.0.1/16`
(`lib/models/clash_config.dart`), so the core could treat the DNS address itself as a fake-IP
destination. HarmonyOS apps also resolve through Huawei HTTPDNS or the system resolver rather than
the VPN DNS server, so the adapter must enable DNS, hijack port 53 and keep the Huawei bootstrap
path direct.

Fix: `vpn_config.ts` uses link `172.19.0.1/30` and DNS `172.19.0.2` (IPv6
`fdfe:dcba:9876::1/126`, DNS `fdfe:dcba:9876::2`); the core's `tun.start` receives address
`172.19.0.1/30` and DNS `0.0.0.0`. `lib/common/task.dart` forces `dns.enable = true` on `ohos`, pins
`tun.dns-hijack` to `any:53` (`defaultDnsHijack` in `lib/models/clash_config.dart`; the core default
is `0.0.0.0:53`), and adds direct rules and fake-IP filter entries for Huawei HTTPDNS
(`139.9.98.98`, `139.9.99.99`) and Huawei domains. `vpn_config.ts` also excludes the HTTPDNS
bootstrap and edge routes from the tunnel. The working profile's `dns.fake-ip-filter` lists
`tailscale`, `ts.net` and `codewhisper.cc`; `task.dart` does not add those, so a profile without them
will fake-IP those names.

Why it works now: the DNS server is outside the fake-IP pool, DNS is enabled and port-53 queries
are hijacked, and the Huawei bootstrap path stays direct. Why it failed before: the DNS address was
inside the fake-IP range, and apps that bypassed VPN DNS never reached the core.

### Fake-IP mappings lost after a core restart

Symptom: after a core restart or profile patch, `pre_handle` logged `fake DNS record 198.18.x
missing` and dropped the flow.

Cause: the fake-IP pool is in memory by default. A restarted core or a newly applied profile starts
with an empty pool, while the client still holds an address from the previous pool. A browser's
in-process cache also keeps the old address until the browser process is killed or its cache is
cleared.

Fix: `lib/common/task.dart` sets `profile.store-fake-ip = true` on `ohos`; the core persists the
pools to `fake-ip.cache` (and `fake-ip6.cache`) and restores them on the next start
(`concord/crates/engine/src/fake_ip_store.rs`).

Why it works now: a restarted core restores the mapping before handling the connection. Why it
failed before: the mapping was gone and `pre_handle` had no record to recover from.

Open: the sniffer is off by default, so a `pre_handle` failure is not recovered by sniffing SNI;
TCP and UDP flows are dropped. The browser's cached address also survives until its process is
killed or its cache is cleared.

### UDP and QUIC through proxy nodes are still open

Symptom: SOCKS5 UDP ASSOCIATE through a node with `udp: true` to `8.8.8.8`, `1.1.1.1`, `223.5.5.5`
and `9.9.9.9` timed out with no reply. Google and Facebook over QUIC intermittently failed with
`ERR_EMPTY_RESPONSE`; TCP was normal.

Cause: not identified. The TCP path through the same nodes works: `openssl s_client` through the TUN
completes TLS 1.3 to `google.com` and `facebook.com`, and `wikipedia.org`, `iana.org` and
`icann.org` load over TCP.

Status: open. The UDP/QUIC failure is separate from the fixes above; no code change is claimed here.

## Why it works now, and why it did not before

The port works because the chain is complete: Tailscale uses the no-netlink interface path; the
core's outbound sockets are no longer dropped by `VpnConnection.protect`; a `dataTransfer`
background task keeps the core's app process alive; the application list is passed as exactly one
of `blockedApplications` or `trustedApplications`; the VPN DNS is outside the fake-IP pool and DNS
is enabled and hijacked; and `store-fake-ip` restores mappings across core restarts.

Before those changes, each item independently broke the chain: netlink denial stopped Tailscale; a
SHA pin rejected the packaged library; an FDSAN close aborted the extension; `protect` cut the
core's outbound traffic; a stale VPN connection returned 2203002; background freezing stalled the
TUN; both application lists were invalid and split-tunnel mode hid DNS; the DNS address overlapped
the fake-IP pool; and a restarted core lost the fake-IP mappings. Fixing any one alone left at least
one of these blockers in place.

## Open items

- UDP and QUIC through the proxy nodes: the tested public resolvers time out and QUIC to Google and
  Facebook intermittently fails while TCP succeeds.
- Fake-IP recovery after a client-side cache: a browser keeps its old fake-IP until its process is
  killed or its cache is cleared; the sniffer is off by default, so a missing record is not
  recovered from SNI.
- The 2203002 path has no same-attempt retry: the extension destroys the stale connection and fails
  the attempt; the next toggle creates a new connection. A stored VPN id and retry are not wired.

## Stages

1. Concord core compiles for HarmonyOS: done — the mobile cdylib builds, including tun and tsnet.
2. Dart side builds with the HarmonyOS Flutter fork: done — the compatibility pass analyses clean
   on the fork and the OHOS platform branches are in place.
3. `ohos/` host project drives the Concord core instead of the Go bridge. The app process runs the
   core (Dart FFI stays as on Android); the VPN extension process owns the TUN and passes its
   descriptor to the app process. The app process installs the platform host whose protect hook
   returns true (the app's own traffic is outside the VPN by application list). The host compiles
   and produces a signed debug HAP; device verification is done.
4. Signed HAP installs on the device; the TCP proxy path and the Tailscale mesh work. UDP/QUIC
   through the proxy nodes is still open.
