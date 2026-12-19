# What is stubbed, faked or missing

This flake runs the real upstream Signal-Server code, but many features depend on external services
that Signal operates themselves. Here is every one of them, what this setup does about it, and what
it would take to make it real.

Sources of the stubs:

* **upstream test stubs** are classes in upstream's `service/src/test/java/.../configuration/`. Upstream
  uses them for `./mvnw integration-test -Ptest-server`. We ship the test jar so they can be selected
  in config.
* **dummy credentials** come from upstream's `test-secrets-bundle.yml`. The server starts with them,
  but every call to the matching external API fails.
* **no-op default** means the server logs "No … found; using default (no-op)" and carries on.

Everything not listed under [Real, self-hosted backends](#real-self-hosted-backends) comes from
upstream's `test.yml` (see `nix/config-overrides.yml` for what is changed).

---

## Registration & anti-abuse

| Feature | Status | Details |
|---|---|---|
| **Phone number verification (SMS / voice)** | **STUB** (upstream `StubRegistrationServiceClientFactory`, `registrationService.type: stub`) | No SMS or call is sent. **Any verification code is accepted.** Sessions live in an in-memory map, so they are lost when the server restarts (accounts that already registered are not affected). The real implementation is a gRPC client for Signal's closed-source registration service. |
| **Captcha** | **no-op default** | No captcha client is installed. When the server asks for a captcha, send the token `noop.noop.registration.noop`. `dynamicConfig.captcha.scoreFloor` is 1.0. The TLS front door serves a stub captcha page at `/captcha/…` (`nix/tls/captcha.html`). It immediately hands that token to the client via `signalcaptcha://`. Signal Desktop loads that page. The Android build doesn't show a captcha page at all: its captcha URL *is* `signalcaptcha://noop.noop.registration.noop`, so it submits the token directly. |
| **Spam filter** | **missing** | The `spam-filter` Maven module is private to Signal (git submodule with a redacted URL). The build excludes it, and every spam/fraud hook falls back to its no-op default: spam checkers, registration fraud checkers, challenge-constraint checkers, registration-recovery checkers and the rate-limit challenge pipeline. **There is no abuse protection beyond the built-in rate limiters.** |
| **Push challenge on registration** | works only if push works | Push is not configured (see below), so clients must use the captcha path. |
| **HLR lookup** (carrier lookup) | dummy credentials | `hlrLookup.apiKey/apiSecret` are placeholders. |
| **Registration WebAuthn / passkeys** | config only | `relyingPartyId: example.org`. Passkey registration will not validate against your domain until you change `registrationWebAuthn` (via `config.local.yml`). |
| **Apple DeviceCheck** (iOS backups attestation) | dummy config | `teamId 0123456789`, `bundleId bundle.name`. |

## Messaging delivery

| Feature | Status | Details |
|---|---|---|
| **APNs (iOS push)** | dummy credentials | Test signing key, `sandbox: true`. Sending a push fails. |
| **FCM (Android push)** | dummy credentials | Fake service-account JSON. Sending a push fails. |
| → consequence | | Clients have to keep the authenticated WebSocket open (`fetchesMessages: true`, like Signal-Android's "no Play Services" mode). The smoke test registers that way. |
| **Sealed sender certificates** | **real, generated** | `signal-server-init` creates a trust root and a server certificate. Clients must ship the trust-root public key (see README). |
| **Message storage** | **real** | FoundationDB (see below). |

## Attachments, media, avatars

| Feature | Status | Details |
|---|---|---|
| **Attachment upload v2/v3/v4** (GCS, TUS, CDN3 storage manager) | **non-functional** | `gcpAttachments.domain: example.com`, `tus.uploadUri: https://example.org/upload`, `cdn3StorageManager.baseUri: https://storage-manager.example.com`, with dummy keys. Clients get upload forms that point nowhere. Fixing this needs a TUS server (Signal's `tus` cdn3 server is not public; any tusd plus matching signed-URL validation could work) or a GCS-compatible endpoint. |
| `attachments.max*SizeInBytes` | changed | Raised from upstream's 1 KiB to 100 MiB. |
| **Legacy CDN bucket / profile avatars** (`cdn`) | **partially real** | Pointed at the local S3 server (versitygw, bucket `cdn`). Upload forms are signed for `SIGNAL_CDN_BASE_URL` (default `http://127.0.0.1:9100/cdn`). Not exercised by the smoke test. Clients must be able to reach that URL. |
| **Message backups** (`backups` tables, SVRB, CDN3) | **non-functional** | Needs SVRB and the CDN3 storage manager, neither of which exists here. |

## Groups & storage sync: storage-service (real, self-hosted)

Signal's open-source [storage-service](https://github.com/signalapp/storage-service) runs on `:8090`. It
serves the groups v2 API (`/v2/groups…`) and storage sync (`/v1/storage…`), backed by
[little_bigtable](https://github.com/bitly/little_bigtable), a sqlite-backed fork of Google's Bigtable
emulator. Data persists in `$SIGNAL_STATE_DIR/bigtable/`.

| Aspect | Status | Details |
|---|---|---|
| Group create / fetch / membership auth | **real** | Covered by the smoke test: profile key credentials and group auth credentials come from the chat server, a 2-member group is created, the second member reads it, and a non-member gets 403. |
| Group changes, invite links, group logs, storage sync | **real code, not smoke-tested** | Same service and backend. |
| Credentials | **real, shared** | `authentication.key` = hex of the chat server's `storageService.userAuthenticationTokenSharedSecret`. `zkConfig.serverSecret` = the chat server's groups zkgroup secret. Both are derived from `secrets.yml` on every start. |
| Account deletion → storage cleanup | **configured, untested** | The chat server is pointed at `http://127.0.0.1:8090` for `DELETE /v1/storage`. |
| **Group avatars** | **partial / untested** | Upload forms (S3 POST policy) are signed for the local versitygw bucket `cdn`, but clients upload to their compiled-in CDN URL. It would have to point at `SIGNAL_CDN_BASE_URL`, and versitygw's POST-policy support is unverified. |
| **Group calls / call links** | **real** (Signal-Calling-Service v144) | `calling_frontend` sits behind `https://sfu.$SIGNAL_DOMAIN` and uses the Rooms table in DynamoDB Local. The `calling_backend` SFU sends media on port 10000 (UDP+TCP) and announces the client-facing addresses (`SIGNAL_TLS_BIND` and `SIGNAL_PUBLIC_IPV4`). It binds its unauthenticated signaling port (8096) to the same address as media, so on a public host that port must be firewalled (the NixOS module only opens 10000). Group-call auth uses the storage-service's `group.externalServiceSecret`; call links use the chat server's calling zkgroup params. The server holds two calling keys: clients with libsignal ≥ 0.101 (Signal Desktop 8.36) ask for `?v101` credentials, older ones (Signal-Android 8.9.1, libsignal 0.92) get pre-v101 credentials. Each client must be built with the matching public params, so `deployment.json` exports both. The frontend accepts both (`--zkparams` / `--old-zkparams`), but requires the current key to be a *standard* (V1) key and the old one a *legacy* (V0) key. Signal-Server's Java API can only generate V0 keys, so `signal-server-init` creates the V1 key with `generate_calling_params` (`nix/calling/0003-generate-calling-params.patch`). It also upgrades older state directories, after which Signal Desktop must be rebuilt. The frontend also hardcodes the SFU's signaling port as 8080, which here is the chat server. `nix/calling/0002-frontend-backend-port.patch` makes it configurable. Single instance, no regions, no metrics (Datadog). |
| Bigtable fidelity | emulator | little_bigtable is a single-process emulator. Some Bigtable filters are unimplemented; storage-service only uses basic family/qualifier/value/key filters, chains and conditional mutations, which it supports. GC happens at read time. |
| Version pin | commit | storage-service has no tag near the chat server's release date, so it is pinned to main at `88085fb` (2026-11-17), which uses libsignal 0.106.1 (the chat server uses 0.108.0). zkgroup formats are compatible, as the smoke test shows. |
| Metrics / OpenTelemetry / GCP Secret Manager | disabled / unused | Configuration is a plain file. |

## Signal-operated companion services (separate projects, not provided)

The server only needs **shared secrets** to mint auth tokens for these. `signal-server-init` generates
random secrets, but none of the services is running:

| Service | Config section | Effect |
|---|---|---|
| Contact Discovery Service (CDSI, SGX enclave) | `directoryV2` | Contact discovery does not work. |
| Secure Value Recovery 2 (PIN / registration lock, SGX) | `svr2` | PIN-based recovery does not work. Clients that require it may block. |
| Secure Value Recovery B (backups) | `svrb` | — |
| Key Transparency | `keyTransparencyService` (`kt.example.com`) | Self-signed test certificates. KT lookups fail. |
| Calling / TURN | **local coturn + stubbed credentials API** | 1:1 calls use coturn from the stack (port 3478, UDP+TCP, listening on `SIGNAL_TLS_BIND`, announced on those addresses and `SIGNAL_PUBLIC_IPV4`). The server can only fetch TURN credentials from Cloudflare's API, so `turn.cloudflare.endpoint` points at a local stand-in (Caddy, `127.0.0.1:8093`). It always returns one static username/password (`$STATE_DIR/turn/password`) to every registered user instead of short-lived per-request credentials. Relays sit on 127.0.0.1 (`allow-loopback-peers`): both call parties always use this TURN server, so they meet there from any network (NAT, Waydroid bridge, `adb reverse`) and only port 3478 has to be reachable. Because of that, peers are restricted to loopback UDP: `no-tcp-relay` (TCP relaying could reach Redis, DynamoDB, … on 127.0.0.1) and every other address range is denied. Group calls and call links: see the Signal-Calling-Service row. |
| MobileCoin payments | `paymentsService` (`externalClients.type: stub`, upstream `StubPaymentsServiceClientsFactory`) | Currency conversion returns nothing. Every refresh would log a `CurrencyConversionManager` warning ("Map must not be empty"). Harmless; that logger is set to ERROR in `nix/config-overrides.yml`. |

## Donations & subscriptions

| Provider | Status |
|---|---|
| Stripe | `apiKey: unset`. Every call fails. |
| Braintree / PayPal | `unset` credentials. The Pub/Sub publisher is the upstream `StubPubSubPublisherFactory`. |
| Google Play Billing | Fake service-account key. |
| Apple App Store | `env: LOCAL_TESTING`, dummy key. |
| Badges / levels / one-time donations | Upstream example values (`TEST` badge, `xts` currency). |

## Operations & misc

| Feature | Status | Details |
|---|---|---|
| **Dynamic configuration** | static (`dynamicConfig.type: static`) | Upstream prod reads it from S3/AppConfig. Here it is a fixed YAML string from `test.yml` (captcha score floor, gRPC allow-all). Override `dynamicConfig.object` in `config.local.yml` to change it (restart required). |
| **ASN table** (IP → ASN, used for abuse heuristics) | **STUB** (upstream `StaticS3ObjectMonitorFactory`, empty) | Upstream polls an S3 bucket on AWS. We swap in the static stub so the server never contacts AWS. You will see one harmless `failed to ungzip the input stream` error at startup because the stub's object is empty. |
| **Call-quality survey** Pub/Sub | upstream `StubPubSubPublisherFactory` | Data is dropped. |
| **Remote config** (`GET /v1/config`) | example only | `EXAMPLE_KEY: VALUE`. Real clients expect many flags here. |
| **OpenTelemetry / metrics export** | disabled | — |
| **TLS** | **private CA** (by design) | Caddy on `$SIGNAL_TLS_PORT` terminates TLS for `chat.` / `storage.` / `cdn.` / `sfu.$SIGNAL_DOMAIN` with a certificate from the stack's own CA (`$SIGNAL_STATE_DIR/tls/ca.pem`). The custom clients trust only that CA, like official clients trust only Signal's. The services behind it speak plain HTTP on localhost. No publicly trusted certificate or ACME is needed, and the host names need no DNS records when clients pin the addresses. |
| **Build expiry** | removed | Upstream clients stop working 90 days after their build/commit date to stay in step with Signal's servers. Both self-hosted builds drop that (Android: `Util.getTimeUntilBuildExpiry`; Desktop: `desktop/0002-no-build-expiry.patch`, otherwise nixpkgs' fixed build date would expire every build at the same day). The server can still expire clients via remote config. |
| `appleDeviceCheck`, `googlePlayBilling`, `deviceCheck`, `idlePrimaryDeviceReminder`, `linkDevice`, `externalRequestFilter`, … | upstream test values | — |

## Real, self-hosted backends

These replace upstream's Docker/Testcontainers-based `type: local` factories with native nixpkgs
services, and they **persist data** in `$SIGNAL_STATE_DIR`:

| Upstream (prod) | Here | Notes |
|---|---|---|
| AWS DynamoDB | **DynamoDB Local** (`dynamodb-local`, unfree license) on `:8100` | `SelfHostedDynamoDbFactory` (`nix/overlay-src`) creates missing tables and never drops existing ones. Table names are upstream's `*_test` names from `DynamoDbExtensionSchema`. DynamoDB Local is a test tool: expect weaker TTL handling and performance than real DynamoDB. |
| Redis Cluster (3 clusters) | one **single-node Redis cluster** on `:7010` | `cacheCluster`, `rateLimitersCluster` and `pushSchedulerCluster` share it. |
| Redis (pubsub) | standalone **Redis** on `:6390` | No persistence. |
| FoundationDB cluster(s) | single-process **FoundationDB 7.3** (`configure new single ssd`) on `:4510` | Server: nixpkgs' 7.3.68. Client: upstream's `fdb-java` 7.3.76 with the **official** `libfdb_c` 7.3.68 release binary, as in Signal's own packaging. nixpkgs' gcc-built `libfdb_c` must not be used: the JNI library in the jar exports its own (libc++) C++ runtime, and the first exception `libfdb_c` throws internally then aborts the JVM. FoundationDB throttles all writes when its disk has < 5% free space (`SIGNAL_FDB_ARGS='--knob_min_available_space_ratio=…'` lowers that; the stack warns at startup). |
| AWS S3 (paged one-time PQ prekeys, CDN) | **versitygw** (posix backend) on `:9100` | We patch upstream to use **path-style** addressing when `endpointOverride` is set (`nix/package.nix`, `postPatch`). |

## Secrets

`signal-server-init` writes `secrets.yml` from upstream's test bundle, then:

* **generates fresh values for**: zkgroup server secret params (groups, and generic params for calling,
  calling-pre-v1.0.1 and chat), the sealed-sender server key, every HMAC/shared secret (CDS, SVR2,
  SVRB, TUS, storage, payments, link-device, collation salt, reporting key, FoundationDB versionstamp
  cipher key, WebAuthn blinding secret) and the local S3 credentials;
* **keeps upstream's dummy values for**: Stripe, Braintree, Google Play, App Store, APNs, FCM, GCS
  signing key, CDN3 client secret, key-transparency client key, Cloudflare TURN token, HLR lookup,
  TLS keystore password. All of these belong to stubbed features listed above.
