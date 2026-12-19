# Self-hosted Signal: server, Android and Desktop from one Nix flake

This repository builds and runs an independent Signal deployment from source:

* **server**: upstream [Signal-Server](https://github.com/signalapp/Signal-Server) (`v20261120.0.0`),
  [storage-service](https://github.com/signalapp/storage-service) (groups v2, storage sync) and
  [Signal-Calling-Service](https://github.com/signalapp/Signal-Calling-Service) (group calls, call
  links), plus coturn for 1:1 calls and every storage backend they need, as native processes. No
  Docker, no AWS/GCP, no Signal-operated service;
* **Signal Android 8.9.1** and **Signal Desktop 8.36.0**, patched to talk to *your* server: its host
  names, its own CA and its keys are compiled in.

External services that can't be self-hosted (SMS verification, push, payments, contact discovery,
PIN backup, …) are stubbed or left out. **[STUBS.md](STUBS.md) lists every one.** What works: registration
(any number, any code), 1:1 and group messaging, profiles, usernames, groups v2 and 1:1 calls. Group
calls and call links run on the real Signal-Calling-Service but are the least tested part; storage
sync is served but not covered by the smoke test.

> For development, research and small private deployments. Registration is open and phone numbers
> are not verified; Signal provides no support for self-hosting.

Requirements: Nix with flakes, `x86_64-linux`. The first build compiles everything from source and
takes a while (the Android build in particular).

## Contents

1. [Try it on one machine](#try-it-on-one-machine)
2. [Deploy a server for others](#deploy-a-server-for-others)
3. [Build the apps](#build-the-apps)
4. [Development setups (USB phone, Waydroid)](#development-setups-usb-phone-waydroid)
5. [Reference](#reference): processes and ports, configuration, state directory, how it's built

## Try it on one machine

```sh
nix run .                       # first run: generates keys + a private CA, then starts everything
nix run .#smoketest             # in another terminal: registers users, sends a message, creates a group
nix run .#export-client-config  # writes deployment/deployment.json for this server
nix run .#signal-desktop        # Signal Desktop for this server (File → Set Up as Standalone Device)
```

Ctrl-C stops the stack. Server state (keys, CA, databases) lives in `~/.local/state/signal-server`,
never in the repository.

## Deploy a server for others

**New server, step by step:**

1. **Fork** this repository. Your fork will hold the description of *your* server, which the apps
   are built from.
2. **Pick a domain** (any name; it doesn't need DNS) and note the server's **public IPv4 address**.
3. **Start the server** from your fork, [on NixOS](#on-nixos) or [on any Linux with
   Nix](#any-linux-with-nix). The first start generates all keys and a private CA (this takes a few
   minutes), then writes `deployment.json` to the state directory.
4. **Open the ports**: TLS port (TCP), 3478 (TCP+UDP), 10000 (TCP+UDP). Behind NAT, forward them.
   Keep 8096 closed.
5. **Publish** the server's `deployment.json` in your fork ([details](#publish-the-client-description)):
   copy it to `deployment/deployment.json` and commit. On NixOS, also update the server's lock on the
   fork (`nix flake update signal-selfhost`) so the startup check sees the new file.
6. **Build the apps** from your fork ([Build the apps](#build-the-apps)): sign the Android APK once
   and share it; Desktop users build it themselves (`nix run <your fork>#signal-desktop`, needs Nix
   on x86_64 Linux).
7. **Back up** the state directory, and move the trust root's private key offline (see below).

Steps 3 and 5 only happen once. Rebuild and redistribute the apps only when the domain, TLS port or
address changes, or when the server's keys are regenerated.

The deployment is described by three things:

| | Default | Meaning |
|---|---|---|
| domain | `signal.test` | Clients use `chat.`, `storage.`, `cdn.` and `sfu.<domain>`. |
| public address | — | The IPv4 address clients connect to. |
| TLS port | 8443 (NixOS module: 443) | One port for all four host names. |

**No DNS records and no public certificate are needed.** The stack runs its own CA, and the client
builds trust only that CA and *pin* the server's address for those host names (like a hosts-file
entry). Any domain works, also one you don't own. If you'd rather have clients use DNS (e.g. the
address may change), see `SIGNAL_CLIENT_STATIC_IPV4` below.

Reachable from clients: **TLS port (TCP), 3478 (TCP+UDP, TURN), 10000 (TCP+UDP, group call media)**.
Nothing else: every other service binds to localhost, except the calling backend's signaling port
8096, which binds with its media port and must stay firewalled.

### On NixOS

```nix
# flake.nix of your server
{
  inputs.signal-selfhost.url = "git+https://<your fork of this repo>";
  outputs = { nixpkgs, signal-selfhost, ... }: {
    nixosConfigurations.myserver = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        signal-selfhost.nixosModules.default
        {
          services.signal-selfhost = {
            enable = true;
            domain = "signal.example.org";
            publicIpv4 = [ "203.0.113.10" ];  # behind NAT: the public address, forward the ports above
            openFirewall = true;
            # tlsPort = 443; listenAddress = "0.0.0.0"; clientStaticIpv4 = null;
            # environment.SIGNAL_SERVER_JAVA_OPTS = "-Xmx2g";
          };
        }
      ];
    };
  };
}
```

The service runs as user `signal-selfhost` with its state in `/var/lib/signal-selfhost`. On every
start it writes the client description to `/var/lib/signal-selfhost/deployment.json`.

### Any Linux with Nix

```sh
SIGNAL_DOMAIN=signal.example.org SIGNAL_TLS_BIND=0.0.0.0 SIGNAL_PUBLIC_IPV4=203.0.113.10 \
  nix run .
```

Run it under your service manager of choice; the stack stops as a whole when any component exits, so
a plain restart policy is enough. The client description is written to
`~/.local/state/signal-server/deployment.json` (or `$SIGNAL_STATE_DIR`).

### Publish the client description

Copy the server's `deployment.json` into your fork of this repo and commit it:

```sh
scp myserver:/var/lib/signal-selfhost/deployment.json deployment/deployment.json  # needs root on the server
git commit -m "Deployment: signal.example.org" deployment/deployment.json
```

It contains **public values only**: domain, port, pinned addresses, the CA certificate, the
sealed-sender trust root and the zkgroup public parameters. Everyone who builds the apps from your
fork gets apps for your server. On the same machine, `nix run .#export-client-config` writes the file
directly.

The stack warns at startup when the flake's `deployment/deployment.json` doesn't match the server.
Clients built from a wrong file can't register or verify the server.

Back up the state directory. Losing it, or running `signal-server-init --force`, creates new keys and
a new CA: every account is lost and all apps must be rebuilt. `client-parameters.env` in it also
holds the sealed-sender trust root's **private** key, which the running server doesn't need; move it
somewhere offline.

### Before you open it up

* **Anyone who can reach the server can register any phone number** with any code (see STUBS.md).
  Keep the server on a network you control (VPN, LAN) if that matters.
* Users find each other by **username**; there is no contact discovery.
* FoundationDB stops accepting writes when its disk has less than 5% free space. The stack warns at
  startup; free space or set `SIGNAL_FDB_ARGS='--knob_min_available_space_ratio=0.01'`.

## Build the apps

Both apps read `deployment/deployment.json`. App id and name of the Android app are set at the top of
`flake.nix` (`androidApp`, default `at.jku.ins.signal` / "Signal INS"); the app installs next to the
regular Signal app.

### Android

```sh
nix build .#signal-android-selfhost            # unsigned APK (arm64-v8a, x86_64)
nix run .#signal-android-install               # sign it: ~/.local/state/signal-server/android/signal-android-selfhost.apk
nix run .#signal-android-install -- --adb [SERIAL]   # sign and install via adb
```

The signing key is created on first use in `~/.local/state/signal-server/android/`. Keep it: Android
only accepts updates signed with the same key. To distribute the app, share the signed APK.

In the app: register with any number and any SMS code (the captcha is handled automatically), then
on the PIN screen use ⋮ → **Disable PIN** (PIN backup isn't part of this stack). Set a username in
the profile so others can find you.

### Desktop

```sh
nix run .#signal-desktop                       # or: nix build .#signal-desktop-selfhost
```

Use **File → Set Up as Standalone Device** to register Desktop as a primary device (upstream Desktop
can only be linked to a phone). The app uses its own profile, `~/.config/Signal-selfhost` (override with
`SIGNAL_SELFHOST_PROFILE=<dir>`), so a regular Signal Desktop profile is never touched.

Notes:

* Desktop still tries to fetch optional resources (localized emoji names) from `updates2.signal.org`
  and logs a harmless certificate error, because only the deployment's CA is trusted.
* Auto-update is off. Rebuild to update.

### How the apps are changed

Official apps hard-code Signal's servers, and since 2025 they reach the chat server through
**libsignal-net**, whose server list and TLS pins are compiled into the Rust library. Both builds
therefore patch libsignal so that it accepts an arbitrary chat server (host, port, root CA, pinned
IPv4 addresses) at runtime:

| Patch | For |
|---|---|
| `android/libsignal/0001-custom-environment.patch` | libsignal 0.92.2 (Rust + Java `Network.CustomEnvironment`), used by Signal-Android 8.9.1 |
| `desktop/libsignal/0001-custom-environment-0.106.2.patch` | libsignal 0.106.2 (Rust + Node/TS `Net({ customServer })`), used by Signal Desktop 8.36.0. Custom servers use websockets over HTTP/1.1 (upstream uses HTTP/2 extended CONNECT, which Caddy lacks). |

Android (`android/nix/signal-selfhost.nix`):

* starts from `.#signal-android-upstream-apk`, a reproducible build of the unmodified Signal-Android
  8.9.1 (this derivation is kept identical; the self-hosted APK overrides it);
* the offline Maven repo gets the rebuilt `libsignal-android`/`libsignal-client` 0.92.2, with updated
  `.module` checksums;
* `android/0001-signal-android-selfhost.patch` has `@SELFHOST_*@` placeholders, filled from
  `deployment.json`: app id, all server URLs, trust root, zk params, captcha, ABIs. It also makes
  OkHttp use the pinned addresses (never the public DoH fallback), submits the stub captcha token
  without a WebView, and removes the 90-day build expiry;
* `res/raw/whisper.store` is replaced by a BKS trust store holding only the deployment's CA.

Desktop (`desktop/signal-desktop.nix`, overriding nixpkgs' from-source `signal-desktop`):

* the patched libsignal native module and its recompiled JS API;
* `desktop/0001-signal-desktop-selfhost.patch`: libsignal-net custom environment for non-`signal.org`
  URLs, pinned DNS entries, **File → Set Up as Standalone Device**;
* `desktop/0002-no-build-expiry.patch`: no build-date expiry. nixpkgs fixes the build date to the
  release date, so otherwise every build would stop working on the same day;
* `config/production.json` (URLs, CA, trust root, zk params, updates off) and
  `build/dns-fallback.json` (pinned addresses), generated from `deployment.json`.

Other clients (signal-cli, libsignal-service, iOS) need the same values: server and storage URLs, the
CA (`tls/ca.pem`), `UNIDENTIFIED_SENDER_TRUST_ROOT` and the zkgroup params from `deployment.json`, the
captcha token `noop.noop.registration.noop` and a permanently open websocket (no FCM/APNs).

## Development setups (USB phone, Waydroid)

With the server on your workstation (`nix run .`, default domain `signal.test`, port 8443, and a
`deployment.json` pinned to `127.0.0.1`):

**Phone on USB**: `adb reverse` forwards the phone's `127.0.0.1` ports to the workstation, so no
network or firewall setup is needed.

```sh
nix run .#signal-android-install -- --usb [SERIAL]      # installs the 127.0.0.1 build + adb reverse
nix run .#signal-android-install -- --reverse [SERIAL]  # re-create the forwards after a replug/adb restart
```

The forwards (8443, 3478, 10000; calls use TCP) end whenever the phone disconnects or the adb server
restarts; the app then can't send anything until you run `--reverse` again.

**Waydroid**: the container reaches the host at `192.168.240.1` (bridge `waydroid0`).

```sh
waydroid session start &                          # before the stack
nix run .                                         # finds waydroid0 and also serves clients there
nix run .#signal-android-install -- --waydroid    # installs the 192.168.240.1 build
```

The stack only adds the `waydroid0` address if the bridge exists when it starts, and only when
`SIGNAL_TLS_BIND` isn't set. Waydroid freezes the container when its window is closed, so keep it
open (`waydroid show-full-ui`) while testing.

All variants (`.#signal-android-selfhost`, `-usb`, `-waydroid`) are the same app with the same
signing key, so you can switch between them with an update. For the Android emulator, build with
`staticIpv4 = [ "10.0.2.2" ]` (see `mkSignalAndroid` in `flake.nix`).

## Reference

### Processes and ports

`signal-server-stack` starts these, waits until each is healthy, and stops all of them when one exits:

| Process | Port (default) | Reachable from |
|---|---|---|
| **Caddy TLS front door** (private CA): `chat.`, `storage.`, `cdn.`, `sfu.$SIGNAL_DOMAIN` by SNI, stub captcha page | **8443** | `SIGNAL_TLS_BIND` |
| **coturn** (TURN for 1:1 calls), relays on 127.0.0.1:49160–49200 | **3478** UDP+TCP | `SIGNAL_TLS_BIND` |
| **Signal-Calling-Service** SFU media | **10000** UDP+TCP | all (binds with signaling, see below) |
| Signal-Calling-Service SFU signaling | 8096 | all unless the stack is localhost-only: **firewall it** |
| Signal-Calling-Service frontend / internal API | 8094 / 8095 | localhost |
| Signal server (HTTP/1.1 + h2c, REST + WebSocket) / admin / gRPC | 8080 / 8081 / 50051 | localhost (`SIGNAL_BIND_HOST`) |
| storage-service (groups v2 + storage sync) / admin | 8090 / 8091 | localhost |
| stub of Cloudflare's TURN credentials API (Caddy) | 8093 | localhost |
| FoundationDB 7.3 (message queues) | 4510 | localhost |
| Redis cluster (1 node; cache, rate limits, push scheduler) / Redis pubsub | 7010 (+ bus 17010) / 6390 | localhost |
| DynamoDB Local (accounts, keys, profiles, call rooms) | 8100 | localhost |
| versitygw S3 (paged PQ prekeys, CDN bucket) | 9100 | localhost |
| little_bigtable (Bigtable emulator, sqlite; groups, storage sync) | 9010 | localhost |

### Configuration (environment)

| Variable | Default |
|---|---|
| `SIGNAL_STATE_DIR` | `$XDG_STATE_HOME/signal-server` (`~/.local/state/signal-server`) |
| `SIGNAL_DOMAIN` / `SIGNAL_TLS_PORT` | `signal.test` / 8443 |
| `SIGNAL_TLS_BIND` | `$SIGNAL_BIND_HOST`: addresses the TLS front door and TURN listen on (space separated; `0.0.0.0` = all) |
| `SIGNAL_PUBLIC_IPV4` | — : addresses clients reach the server at (needed with `0.0.0.0`; behind NAT the public address). Announced for TURN and call media, pinned in clients. |
| `SIGNAL_CLIENT_STATIC_IPV4` | `$SIGNAL_PUBLIC_IPV4`, else `127.0.0.1`: addresses written to `deployment.json` and pinned in the apps. Set to an empty string to make the apps use DNS (then create records for the four host names). |
| `SIGNAL_TLS_EXTRA_SANS` | extra certificate SANs, e.g. `IP:192.168.1.10` |
| `SIGNAL_BIND_HOST` | `127.0.0.1`: the Signal server's own plain-HTTP/gRPC ports (only for debugging) |
| `SIGNAL_SERVER_JAVA_OPTS` / `SIGNAL_STORAGE_JAVA_OPTS` | extra JVM flags (e.g. `-Xmx2g`) |
| `SIGNAL_FDB_ARGS` | extra `fdbserver` arguments (knobs) |
| `SIGNAL_CDN_BASE_URL` | `https://cdn.$SIGNAL_DOMAIN:$SIGNAL_TLS_PORT` |
| `SIGNAL_HTTP_PORT`, `SIGNAL_ADMIN_PORT`, `SIGNAL_GRPC_PORT`, `SIGNAL_STORAGE_PORT`, `SIGNAL_STORAGE_ADMIN_PORT`, `SIGNAL_DYNAMODB_PORT`, `SIGNAL_REDIS_CLUSTER_PORT`, `SIGNAL_REDIS_PUBSUB_PORT`, `SIGNAL_FDB_PORT`, `SIGNAL_S3_PORT`, `SIGNAL_BIGTABLE_PORT`, `SIGNAL_TURN_PORT`, `SIGNAL_TURN_RELAY_MIN_PORT`, `SIGNAL_TURN_RELAY_MAX_PORT`, `SIGNAL_TURN_CREDENTIALS_PORT`, `SIGNAL_CALLING_FRONTEND_PORT`, `SIGNAL_CALLING_FRONTEND_INTERNAL_PORT`, `SIGNAL_CALLING_BACKEND_PORT`, `SIGNAL_CALLING_MEDIA_PORT` | see the ports table |
| `SIGNAL_URL` / `SIGNAL_STORAGE_URL` (smoke test only) | `http://127.0.0.1:8080` / `http://127.0.0.1:8090` |

Changing the domain, TLS port or pinned addresses requires re-exporting `deployment.json` and
rebuilding the apps. The TURN port and media port are handed to clients by the server, so they can
change without a rebuild.

### State directory

```
$SIGNAL_STATE_DIR/
├── secrets.yml               # secrets bundle (0600): generated keys + upstream dummy creds
├── identity.env              # non-secret generated values used to render config.yml
├── client-parameters.env     # public params for clients (+ the trust root's private key: move it offline)
├── deployment.json           # client description, rewritten on every start (public)
├── config.yml                # rendered on every start: upstream test.yml ⊕ nix/config-overrides.yml
├── config.local.yml          # optional, yours: deep-merged last
├── storage.env               # storage-service secret (group external-service secret)
├── storage-config.yml        # storage-service config: its test.yml ⊕ nix/storage-config-overrides.yml
├── storage-config.local.yml  # optional, yours, merged last
├── tls/                      # private CA (kept forever: compiled into the apps) + leaf certificate
├── turn/                     # coturn config + static password
├── Caddyfile                 # rendered on every start
├── android/                  # APK signing key (signal-android-install)
├── fdb/ redis-cluster/ redis-pubsub/ dynamodb/ s3/ bigtable/ caddy/
└── logs/                     # component logs (the Signal server itself logs to stdout)
```

`config.local.yml` is the place for server configuration changes, e.g.:

```yaml
remoteConfig:
  globalConfig:
    android.someFlag: "true"
registrationWebAuthn:
  relyingPartyId: signal.example.net
  origins: [ "https://signal.example.net" ]
```

`signal-server-init --force` (`nix run .#init -- --force`) regenerates **all** keys (not the CA;
delete `tls/` for that).

### Other outputs

```sh
nix build .#signal-server           # bin/signal-server, bin/signal-server-java, bin/signal-server-keygen
nix build .#signal-storage-service  # bin/signal-storage-service (`server <config.yml>`)
nix build .#signal-calling-service  # calling_backend, calling_frontend, calling_bootstrap_dynamodb, generate_calling_params
nix build .#signal-android-upstream-apk  # unmodified Signal-Android 8.9.1 (Signal's servers)
nix develop                         # shell with the server, fdbcli, redis-cli, versitygw, DynamoDB Local, JDK 27, maven
signal-server --help                # upstream Dropwizard commands (zkparams, certificate, …)
```

### How it's put together

| File | What |
|---|---|
| `flake.nix` | inputs (pinned upstream sources), packages, apps, NixOS module, Android app id/name |
| `deployment/deployment.json` | the deployment the apps are built for (public values) |
| `nix/module.nix` | NixOS module `services.signal-selfhost` |
| `nix/stack.nix` | `signal-server-init`, `signal-server-stack`, `signal-server-export-client-config`, `signal-server-smoketest` |
| `nix/package.nix` | Signal-Server, `maven.buildMavenPackage`. Compiles tests (they contain the stubs) but doesn't run them; patched protoc binaries; S3 path-style addressing; `nix/overlay-src`; official `libfdb_c` |
| `nix/overlay-src/` | `SelfHostedDynamoDbFactory` (`dynamoDbClient.type: selfhost`) and `SelfHostedKeygen` |
| `nix/config-overrides.yml` | everything changed relative to upstream's `test.yml` |
| `nix/storage-service.nix`, `nix/storage-overlay-src/`, `nix/storage-config-overrides.yml` | storage-service build, emulator-backed Bigtable config |
| `nix/calling-service.nix`, `nix/calling/*.patch` | Signal-Calling-Service build: DynamoDB bootstrap for a local endpoint, configurable SFU signaling port, V1 call link key generator |
| `nix/little-bigtable.nix` | bitly/little_bigtable |
| `nix/smoketest/SmokeTest.java` | end-to-end check (Java source launcher) |
| `android/` | Signal-Android build (`nix/signal-build.nix`, reproducible upstream), self-host overlay, libsignal patch, install helper |
| `desktop/` | Signal Desktop override, patches |

### Updating upstream

1. Change the tag in `flake.nix` (`signal-server-src`) and `version`, then run `nix flake update signal-server-src`.
2. If upstream bumped `protobuf.version` / `grpc.version` in its root `pom.xml`, update the two
   `mavenExe` URLs/hashes in `nix/package.nix`.
3. Set `mvnHash` to `""`, build `.#signal-server`, and copy the hash Nix reports.
4. The `--replace-fail` substitutions in `postPatch` fail loudly if upstream code moved. Re-check
   `test.yml` against `nix/config-overrides.yml`, then run the smoke test.
5. storage-service is pinned to a commit; update it and redo steps 2–3 for `nix/storage-service.nix`.
   Keep its libsignal roughly in step with the chat server's.
6. When nixpkgs bumps FoundationDB, update the `libfdb_c` hash in `nix/package.nix` (same version).

## Licence

This repository's own files (Nix expressions, scripts, documentation) are licensed under the
[European Union Public Licence v1.2](LICENSE) (EUPL-1.2). Exceptions:

* **Patches** (`*.patch`) modify upstream code and are licensed under the licence of the code they
  patch: Signal-Server, storage-service, Signal-Calling-Service, libsignal and Signal Desktop are
  AGPL-3.0-only, Signal-Android is GPL-3.0-only.
* **Java sources** marked `SPDX-License-Identifier: AGPL-3.0-only` (`nix/overlay-src/`,
  `nix/storage-overlay-src/`, `nix/smoketest/`) are part of, or built into, the AGPL components.
* `android/signal/verification-metadata*.xml` comes from Signal-Android (GPL-3.0-only).
* `android/vendor/maven-fetcher/` is MIT-licensed (see its `LICENSE`).

The software this repository builds keeps its upstream licences. Running a modified Signal server
for others triggers AGPL-3.0's obligation to offer its source; publishing your fork satisfies that.
