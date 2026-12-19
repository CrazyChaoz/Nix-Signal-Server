{
  writeShellApplication,
  signal-server,
  signal-storage-service,
  little-bigtable,
  signal-calling-service,
  foundationdb,
  redis,
  dynamodb-local,
  versitygw,
  caddy,
  coturn,
  yq-go,
  jq,
  openssl,
  curl,
  coreutils,
  gnused,
  gnugrep,
  procps,
  iproute2,
  # deployment/deployment.json of the flake (or null): the stack warns when it doesn't describe this
  # server, i.e. when clients built from the flake would not work with it
  deploymentFile ? null,
}:

let
  upstreamConfig = "${signal-server}/share/signal-server/upstream-test-config";
  upstreamStorageConfig = "${signal-storage-service}/share/signal-storage-service/upstream-test-config";

  # Shared defaults; every value can be overridden through the environment
  defaults = ''
    STATE_DIR="''${SIGNAL_STATE_DIR:-''${XDG_STATE_HOME:-$HOME/.local/state}/signal-server}"
    export SIGNAL_STATE_DIR="$STATE_DIR"
    BIND_HOST="''${SIGNAL_BIND_HOST:-127.0.0.1}"
    HTTP_PORT="''${SIGNAL_HTTP_PORT:-8080}"
    ADMIN_PORT="''${SIGNAL_ADMIN_PORT:-8081}"
    GRPC_PORT="''${SIGNAL_GRPC_PORT:-50051}"
    DYNAMODB_PORT="''${SIGNAL_DYNAMODB_PORT:-8100}"
    REDIS_CLUSTER_PORT="''${SIGNAL_REDIS_CLUSTER_PORT:-7010}"
    REDIS_PUBSUB_PORT="''${SIGNAL_REDIS_PUBSUB_PORT:-6390}"
    FDB_PORT="''${SIGNAL_FDB_PORT:-4510}"
    S3_PORT="''${SIGNAL_S3_PORT:-9100}"
    STORAGE_PORT="''${SIGNAL_STORAGE_PORT:-8090}"
    STORAGE_ADMIN_PORT="''${SIGNAL_STORAGE_ADMIN_PORT:-8091}"
    BIGTABLE_PORT="''${SIGNAL_BIGTABLE_PORT:-9010}"
    # TLS front door for real clients: chat.$DOMAIN, storage.$DOMAIN, cdn.$DOMAIN on one port (SNI)
    DOMAIN="''${SIGNAL_DOMAIN:-signal.test}"
    TLS_PORT="''${SIGNAL_TLS_PORT:-8443}"
    # Addresses the public services (TLS front door, TURN, group call media) listen on; 0.0.0.0 = all
    TLS_BIND="''${SIGNAL_TLS_BIND:-$BIND_HOST}"
    # Addresses clients reach the server at (space/comma separated), e.g. the public IPv4 of a server
    # behind NAT. Used for TURN/ICE candidates and, by default, pinned in client builds. Default: the
    # TLS_BIND addresses.
    PUBLIC_IPV4="''${SIGNAL_PUBLIC_IPV4:-}"
    PUBLIC_IPV4="''${PUBLIC_IPV4//,/ }"
    # Extra subjectAltNames for the server certificate, e.g. "IP:192.168.1.10,DNS:signal.lan"
    TLS_EXTRA_SANS="''${SIGNAL_TLS_EXTRA_SANS:-}"
    # TURN relay for 1:1 calls (coturn), listening on the TLS front door's addresses
    TURN_PORT="''${SIGNAL_TURN_PORT:-3478}"
    TURN_RELAY_MIN_PORT="''${SIGNAL_TURN_RELAY_MIN_PORT:-49160}"
    TURN_RELAY_MAX_PORT="''${SIGNAL_TURN_RELAY_MAX_PORT:-49200}"
    # local stand-in for Cloudflare's TURN credentials API (served by Caddy)
    TURN_CREDENTIALS_PORT="''${SIGNAL_TURN_CREDENTIALS_PORT:-8093}"
    # Signal-Calling-Service (group calls, call links): frontend behind https://sfu.$DOMAIN, SFU media
    # on the TLS front door's addresses
    CALLING_FRONTEND_PORT="''${SIGNAL_CALLING_FRONTEND_PORT:-8094}"
    CALLING_FRONTEND_INTERNAL_PORT="''${SIGNAL_CALLING_FRONTEND_INTERNAL_PORT:-8095}"
    CALLING_BACKEND_PORT="''${SIGNAL_CALLING_BACKEND_PORT:-8096}"
    CALLING_MEDIA_PORT="''${SIGNAL_CALLING_MEDIA_PORT:-10000}"
    # Public URL of the CDN bucket (profile / group avatar upload forms are signed for it)
    CDN_BASE_URL="''${SIGNAL_CDN_BASE_URL:-https://cdn.$DOMAIN:$TLS_PORT}"
  '';

  # write_deployment_json <file>: the *public* description of this server that client builds need
  # (deployment/deployment.json). Addresses pinned in clients: $SIGNAL_CLIENT_STATIC_IPV4 if set (an
  # empty value means "use DNS"), else $SIGNAL_PUBLIC_IPV4, else 127.0.0.1.
  writeDeploymentJson = ''
    write_deployment_json() {
      local out="$1" static
      if [[ -n "''${SIGNAL_CLIENT_STATIC_IPV4+set}" ]]; then
        static="$SIGNAL_CLIENT_STATIC_IPV4"
      elif [[ -n "$PUBLIC_IPV4" ]]; then
        static="$PUBLIC_IPV4"
      else
        static="127.0.0.1"
      fi
      for f in client-parameters.env tls/ca.pem; do
        if [[ ! -f "$STATE_DIR/$f" ]]; then
          echo "$STATE_DIR/$f missing; run signal-server-init first" >&2
          return 1
        fi
      done
      (
        # shellcheck disable=SC1091
        source "$STATE_DIR/client-parameters.env"
        mkdir -p "$(dirname "$out")"
        jq -n \
          --arg domain "$DOMAIN" \
          --argjson tlsPort "$TLS_PORT" \
          --arg staticIpv4 "''${static//,/ }" \
          --rawfile ca "$STATE_DIR/tls/ca.pem" \
          --arg trustRoot "$UNIDENTIFIED_SENDER_TRUST_ROOT" \
          --arg zkgroup "$ZKGROUP_SERVER_PUBLIC_PARAMS" \
          --arg calling "$GENERIC_SERVER_PUBLIC_PARAMS_CALLING" \
          --arg callingPreV101 "$GENERIC_SERVER_PUBLIC_PARAMS_CALLING_PRE_V101" \
          --arg chat "$GENERIC_SERVER_PUBLIC_PARAMS_CHAT" \
          '{
            domain: $domain,
            tlsPort: $tlsPort,
            hosts: { chat: "chat.\($domain)", storage: "storage.\($domain)", cdn: "cdn.\($domain)", sfu: "sfu.\($domain)" },
            staticIpv4: ($staticIpv4 | split(" ") | map(select(length > 0))),
            certificateAuthorityPem: $ca,
            unidentifiedSenderTrustRoot: $trustRoot,
            zkgroupServerPublicParams: $zkgroup,
            genericServerPublicParamsCalling: $calling,
            # call link credentials for clients with libsignal < 0.101 (the server signs those with the
            # pre-v101 calling key unless the client asks for ?v101), e.g. Signal-Android 8.9.1
            genericServerPublicParamsCallingPreV101: $callingPreV101,
            genericServerPublicParamsChat: $chat
          }' > "$out.tmp"
        mv "$out.tmp" "$out"
      )
    }
  '';

  signal-server-init = writeShellApplication {
    name = "signal-server-init";
    runtimeInputs = [
      signal-server
      signal-calling-service # generate_calling_params
      yq-go
      openssl
      coreutils
      gnused
      gnugrep
    ];
    text = ''
      STATE_DIR="''${SIGNAL_STATE_DIR:-''${XDG_STATE_HOME:-$HOME/.local/state}/signal-server}"

      if [[ "''${1:-}" == "--force" ]]; then
        FORCE=1
      else
        FORCE=0
      fi

      mkdir -p "$STATE_DIR"
      chmod 700 "$STATE_DIR"
      umask 077

      # storage-service (groups) secret that the chat server does not know about. Generated separately so that
      # state directories created before groups support get it too.
      ensure_storage_env() {
        if [[ ! -f "$STATE_DIR/storage.env" || "$FORCE" == 1 ]]; then
          echo "GROUP_EXTERNAL_SERVICE_SECRET_HEX=$(openssl rand -hex 32)" > "$STATE_DIR/storage.env"
        fi
      }

      # Private CA for the TLS front door. Its certificate gets compiled into custom clients, so it is
      # created once and kept, even with --force (delete $STATE_DIR/tls to replace it).
      ensure_ca() {
        mkdir -p "$STATE_DIR/tls"
        if [[ ! -f "$STATE_DIR/tls/ca.key" ]]; then
          echo "signal-server-init: creating private CA in $STATE_DIR/tls" >&2
          openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
            -subj "/CN=Self-hosted Signal test CA" \
            -addext "basicConstraints=critical,CA:TRUE" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" \
            -keyout "$STATE_DIR/tls/ca.key" -out "$STATE_DIR/tls/ca.pem" 2>/dev/null
          openssl x509 -in "$STATE_DIR/tls/ca.pem" -outform DER -out "$STATE_DIR/tls/ca.der"
          chmod 644 "$STATE_DIR/tls/ca.pem" "$STATE_DIR/tls/ca.der"
        fi
      }

      # The current call link key (callingZkConfigV101, used for clients with libsignal >= 0.101) must be
      # a "standard" (V1) GenericServerSecretParams: Signal-Calling-Service aborts on a legacy (V0) one.
      # Signal-Server's Java API can only generate V0 keys, so it comes from the calling service's
      # generator. Older state directories get their V0 key replaced (clients using it need a rebuild).
      ensure_v1_calling_params() {
        local current version
        current="$(yq '.["callingZkConfigV101.serverSecret"]' "$STATE_DIR/secrets.yml")"
        version="$(printf '%s' "$current" | base64 -d 2>/dev/null | head -c1 | od -An -tu1 | tr -d ' ')"
        if [[ "$version" == 1 ]]; then
          return
        fi
        local secret="" public=""
        while IFS='=' read -r key value; do
          case "$key" in
            SECRET) secret="$value" ;;
            PUBLIC) public="$value" ;;
          esac
        done < <(generate_calling_params)
        V="$secret" yq -i '.["callingZkConfigV101.serverSecret"] = strenv(V)' "$STATE_DIR/secrets.yml"
        if [[ -f "$STATE_DIR/client-parameters.env" ]]; then
          sed -i "s|^GENERIC_SERVER_PUBLIC_PARAMS_CALLING=.*|GENERIC_SERVER_PUBLIC_PARAMS_CALLING=$public|" \
            "$STATE_DIR/client-parameters.env"
        fi
        if [[ "''${1:-}" == migrate ]]; then
          echo "signal-server-init: replaced the legacy (V0) call link key with a V1 key." >&2
          echo "signal-server-init: run 'nix run .#export-client-config' and rebuild clients built with" >&2
          echo "signal-server-init: genericServerPublicParamsCalling (Signal Desktop)." >&2
        fi
      }

      if [[ -f "$STATE_DIR/secrets.yml" && "$FORCE" != 1 ]]; then
        ensure_storage_env
        ensure_ca
        ensure_v1_calling_params migrate
        echo "signal-server-init: $STATE_DIR already initialised (use --force to regenerate ALL keys)" >&2
        exit 0
      fi
      ensure_storage_env
      ensure_ca

      echo "signal-server-init: generating server identities in $STATE_DIR" >&2

      # --- cryptographic identities -----------------------------------------------------------
      declare -A K
      while IFS='=' read -r key value; do
        [[ -n "$key" ]] && K[$key]="$value"
      done < <(signal-server-keygen)

      for required in ZK_GROUPS_SECRET ZK_GROUPS_PUBLIC ZK_CALLING_PRE_V101_SECRET ZK_CALLING_SECRET ZK_CHAT_SECRET \
                      UD_TRUST_ROOT_PUBLIC UD_CERTIFICATE UD_PRIVATE_KEY; do
        if [[ -z "''${K[$required]:-}" ]]; then
          echo "signal-server-init: keygen did not produce $required" >&2
          exit 1
        fi
      done

      rand() { openssl rand -base64 "$1"; }

      S3_ACCESS_KEY="signal$(openssl rand -hex 6)"
      S3_SECRET_KEY="$(openssl rand -hex 24)"

      # --- secrets bundle ---------------------------------------------------------------------
      # Start from upstream's test bundle (dummy credentials for every stubbed external service, see STUBS.md)
      # and replace everything that actually protects this server with fresh random values.
      cp ${upstreamConfig}/test-secrets-bundle.yml "$STATE_DIR/secrets.yml"
      chmod 600 "$STATE_DIR/secrets.yml"

      setsecret() {
        V="$2" yq -i ".[\"$1\"] = strenv(V)" "$STATE_DIR/secrets.yml"
      }

      setsecret aws.accessKeyId "$S3_ACCESS_KEY"
      setsecret aws.secretAccessKey "$S3_SECRET_KEY"
      setsecret cdn.accessKey "$S3_ACCESS_KEY"
      setsecret cdn.accessSecret "$S3_SECRET_KEY"

      setsecret zkConfig-libsignal-0.42.serverSecret "''${K[ZK_GROUPS_SECRET]}"
      setsecret callingZkConfigPreV101.serverSecret "''${K[ZK_CALLING_PRE_V101_SECRET]}"
      setsecret callingZkConfigV101.serverSecret "''${K[ZK_CALLING_SECRET]}"
      setsecret chatZkConfig.serverSecret "''${K[ZK_CHAT_SECRET]}"
      setsecret unidentifiedDelivery.privateKey "''${K[UD_PRIVATE_KEY]}"

      for s in directoryV2.client.userAuthenticationTokenSharedSecret directoryV2.client.userIdTokenSharedSecret \
               svr2.userAuthenticationTokenSharedSecret svr2.userIdTokenSharedSecret \
               svrb.userAuthenticationTokenSharedSecret svrb.userIdTokenSharedSecret \
               tus.userAuthenticationTokenSharedSecret \
               storageService.userAuthenticationTokenSharedSecret \
               paymentsService.userAuthenticationTokenSharedSecret \
               foundationDbMessages.versionstampCipherKey.0 \
               registrationWebAuthn.userHandleBlindingSecret; do
        setsecret "$s" "$(rand 32)"
      done
      for s in currentReportingKey.secret currentReportingKey.salt registrationService.collationKeySalt \
               linkDevice.secret stripe.idempotencyKeyGenerator; do
        setsecret "$s" "$(rand 16)"
      done

      # --- identities clients need to know ---------------------------------------------------
      {
        echo "# Public parameters a Signal client must be built with to talk to THIS server."
        echo "# Generated $(date -u +%Y-%m-%dT%H:%M:%SZ). Keep the *_PRIVATE value offline; the server does not need it."
        echo "UNIDENTIFIED_SENDER_TRUST_ROOT=''${K[UD_TRUST_ROOT_PUBLIC]}"
        echo "ZKGROUP_SERVER_PUBLIC_PARAMS=''${K[ZK_GROUPS_PUBLIC]}"
        echo "GENERIC_SERVER_PUBLIC_PARAMS_CALLING=''${K[ZK_CALLING_PUBLIC]}"
        echo "GENERIC_SERVER_PUBLIC_PARAMS_CALLING_PRE_V101=''${K[ZK_CALLING_PRE_V101_PUBLIC]}"
        echo "GENERIC_SERVER_PUBLIC_PARAMS_CHAT=''${K[ZK_CHAT_PUBLIC]}"
        echo "UNIDENTIFIED_SENDER_TRUST_ROOT_PRIVATE=''${K[UD_TRUST_ROOT_PRIVATE]}"
      } > "$STATE_DIR/client-parameters.env"

      # replaces the V0 key from signal-server-keygen (see ensure_v1_calling_params)
      ensure_v1_calling_params

      # Values the config renderer needs on every start (non-secret)
      {
        echo "UD_CERTIFICATE=''${K[UD_CERTIFICATE]}"
        echo "ZK_GROUPS_PUBLIC=''${K[ZK_GROUPS_PUBLIC]}"
        echo "S3_ACCESS_KEY=$S3_ACCESS_KEY"
        echo "S3_SECRET_KEY=$S3_SECRET_KEY"
      } > "$STATE_DIR/identity.env"

      echo "signal-server-init: done. Client parameters: $STATE_DIR/client-parameters.env" >&2
    '';
  };

  signal-server-stack = writeShellApplication {
    name = "signal-server-stack";
    # single-quoted '$' is intentional (redis keyspace flags, yq expressions)
    excludeShellChecks = [
      "SC2016"
      "SC2329" # cleanup is called from traps
    ];
    runtimeInputs = [
      signal-server
      signal-server-init
      signal-storage-service
      little-bigtable
      foundationdb
      redis
      dynamodb-local
      versitygw
      caddy
      coturn
      signal-calling-service
      openssl
      jq
      yq-go
      curl
      coreutils
      gnused
      gnugrep
      procps
      iproute2
    ];
    text = ''
      ${defaults}
      ${writeDeploymentJson}

      # Waydroid (development): if its bridge exists and no explicit bind list was given, serve clients there too
      # (TLS front door, TURN and group call media). Start the Waydroid session before the stack.
      if [[ -z "''${SIGNAL_TLS_BIND:-}" ]]; then
        WAYDROID_IP="$(ip -4 -o addr show dev waydroid0 2>/dev/null | sed -n 's/.* inet \([0-9.]*\)\/.*/\1/p' | head -n1)"
        if [[ -n "$WAYDROID_IP" && " $TLS_BIND " != *" $WAYDROID_IP "* ]]; then
          TLS_BIND="$TLS_BIND $WAYDROID_IP"
          echo "signal-server-stack: Waydroid bridge found, also serving clients on $WAYDROID_IP" >&2
        fi
      fi

      # Addresses handed to clients for TURN and group call media: the concrete listen addresses plus
      # the public ones (NAT)
      MEDIA_IPS=""
      for ip in $TLS_BIND $PUBLIC_IPV4; do
        if [[ "$ip" != 0.0.0.0 && " $MEDIA_IPS " != *" $ip "* ]]; then MEDIA_IPS="''${MEDIA_IPS:+$MEDIA_IPS }$ip"; fi
      done
      if [[ -z "$MEDIA_IPS" ]]; then
        echo "signal-server-stack: SIGNAL_TLS_BIND=0.0.0.0 needs SIGNAL_PUBLIC_IPV4 (the address clients connect to)" >&2
        exit 1
      fi

      signal-server-init
      # shellcheck disable=SC1091
      source "$STATE_DIR/identity.env"
      # shellcheck disable=SC1091
      source "$STATE_DIR/storage.env"

      LOG_DIR="$STATE_DIR/logs"
      mkdir -p "$LOG_DIR" "$STATE_DIR"/{s3/meta,s3/data/prekeys,s3/data/cdn,fdb/data,fdb/logs,redis-cluster,redis-pubsub,dynamodb,bigtable,caddy}

      PIDS=()
      cleanup() {
        trap - EXIT INT TERM
        echo "signal-server-stack: shutting down" >&2
        for pid in "''${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
        wait 2>/dev/null || true
      }
      trap cleanup EXIT
      trap 'cleanup; exit 0' INT TERM

      wait_for() {
        local what="$1"; shift
        for _ in $(seq 1 120); do
          if "$@" >/dev/null 2>&1; then return 0; fi
          sleep 0.5
        done
        echo "signal-server-stack: timed out waiting for $what (logs in $LOG_DIR)" >&2
        exit 1
      }

      # --- FoundationDB (message storage) -----------------------------------------------------
      CLUSTER_FILE="$STATE_DIR/fdb/fdb.cluster"
      FDB_NEW=0
      if [[ ! -f "$CLUSTER_FILE" ]]; then
        echo "signal:$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')@127.0.0.1:$FDB_PORT" > "$CLUSTER_FILE"
        FDB_NEW=1
      fi
      # A slow disk (e.g. while big builds run on the same machine) must not take the database down:
      # only warn about slow I/O instead of failing with io_timeout.
      # FoundationDB stops accepting writes (every request then times out) when its disk has less than
      # 5% free space, however large the disk is
      FDB_DISK_USED="$(df --output=pcent "$STATE_DIR/fdb/data" | tail -n1 | tr -dc 0-9)"
      if (( FDB_DISK_USED >= 94 )); then
        echo "signal-server-stack: WARNING: the disk holding $STATE_DIR is $FDB_DISK_USED% full. FoundationDB throttles" >&2
        echo "signal-server-stack: WARNING: all writes to zero below 5% free space (messages fail with timeouts)." >&2
        echo "signal-server-stack: WARNING: Free space, or lower the limit: SIGNAL_FDB_ARGS='--knob_min_available_space_ratio=0.01'" >&2
      fi
      # extra fdbserver arguments, e.g. knobs (word-split on purpose)
      read -r -a FDB_EXTRA_ARGS <<< "''${SIGNAL_FDB_ARGS:-}"
      fdbserver -p "127.0.0.1:$FDB_PORT" -C "$CLUSTER_FILE" -d "$STATE_DIR/fdb/data" -L "$STATE_DIR/fdb/logs" \
        --io-trust-seconds 300 --io-trust-warn-only "''${FDB_EXTRA_ARGS[@]}" \
        > "$LOG_DIR/fdbserver.log" 2>&1 &
      PIDS+=($!)
      if [[ "$FDB_NEW" == 1 ]]; then
        fdbcli -C "$CLUSTER_FILE" --timeout 30 --exec "configure new single ssd" >> "$LOG_DIR/fdbserver.log" 2>&1
      fi
      wait_for FoundationDB sh -c "fdbcli -C '$CLUSTER_FILE' --timeout 5 --exec 'status minimal' | grep -q 'available'"
      echo "signal-server-stack: FoundationDB ready on :$FDB_PORT" >&2

      # --- Redis: one single-node cluster (cache, rate limits, push scheduling) + one standalone (pubsub) ---
      redis-server --bind 127.0.0.1 --port "$REDIS_CLUSTER_PORT" --dir "$STATE_DIR/redis-cluster" \
        --cluster-enabled yes --cluster-config-file nodes.conf --cluster-announce-ip 127.0.0.1 \
        --appendonly yes --notify-keyspace-events 'K$glz' \
        > "$LOG_DIR/redis-cluster.log" 2>&1 &
      PIDS+=($!)
      redis-server --bind 127.0.0.1 --port "$REDIS_PUBSUB_PORT" --dir "$STATE_DIR/redis-pubsub" \
        --save "" --appendonly no --notify-keyspace-events 'K$glz' \
        > "$LOG_DIR/redis-pubsub.log" 2>&1 &
      PIDS+=($!)
      wait_for "redis cluster node" redis-cli -p "$REDIS_CLUSTER_PORT" ping
      wait_for "redis pubsub" redis-cli -p "$REDIS_PUBSUB_PORT" ping
      if ! redis-cli -p "$REDIS_CLUSTER_PORT" cluster info | grep -q 'cluster_state:ok'; then
        redis-cli -p "$REDIS_CLUSTER_PORT" cluster addslotsrange 0 16383 >/dev/null
      fi
      wait_for "redis cluster state ok" sh -c "redis-cli -p $REDIS_CLUSTER_PORT cluster info | grep -q cluster_state:ok"
      echo "signal-server-stack: Redis ready on :$REDIS_CLUSTER_PORT (cluster) and :$REDIS_PUBSUB_PORT (pubsub)" >&2

      # --- DynamoDB Local (accounts, keys, profiles, ...) ---------------------------------------
      (cd "$STATE_DIR/dynamodb" && exec dynamodb-local -sharedDb -dbPath "$STATE_DIR/dynamodb" \
        -port "$DYNAMODB_PORT" -disableTelemetry) > "$LOG_DIR/dynamodb.log" 2>&1 &
      PIDS+=($!)
      wait_for "DynamoDB Local" curl -s -o /dev/null "http://127.0.0.1:$DYNAMODB_PORT"
      echo "signal-server-stack: DynamoDB Local ready on :$DYNAMODB_PORT" >&2

      # --- S3-compatible object storage (paged KEM prekeys, CDN bucket) -----------------------
      versitygw --port "127.0.0.1:$S3_PORT" --access "$S3_ACCESS_KEY" --secret "$S3_SECRET_KEY" \
        posix --sidecar "$STATE_DIR/s3/meta" "$STATE_DIR/s3/data" > "$LOG_DIR/s3.log" 2>&1 &
      PIDS+=($!)
      wait_for "S3 (versitygw)" curl -s -o /dev/null "http://127.0.0.1:$S3_PORT"
      echo "signal-server-stack: S3 (versitygw) ready on :$S3_PORT" >&2

      # --- Bigtable emulator with sqlite persistence (storage-service: groups, storage sync) -----
      little_bigtable -host 127.0.0.1 -port "$BIGTABLE_PORT" -db-file "$STATE_DIR/bigtable/little_bigtable.db" \
        > "$LOG_DIR/bigtable.log" 2>&1 &
      PIDS+=($!)
      wait_for "Bigtable emulator (little_bigtable)" bash -c "exec 3<>/dev/tcp/127.0.0.1/$BIGTABLE_PORT"
      echo "signal-server-stack: Bigtable emulator ready on :$BIGTABLE_PORT" >&2

      # --- render configuration ---------------------------------------------------------------
      sed \
        -e "s|@STATE_DIR@|$STATE_DIR|g" \
        -e "s|@BIND_HOST@|$BIND_HOST|g" \
        -e "s|@HTTP_PORT@|$HTTP_PORT|g" \
        -e "s|@ADMIN_PORT@|$ADMIN_PORT|g" \
        -e "s|@GRPC_PORT@|$GRPC_PORT|g" \
        -e "s|@DYNAMODB_PORT@|$DYNAMODB_PORT|g" \
        -e "s|@REDIS_CLUSTER_PORT@|$REDIS_CLUSTER_PORT|g" \
        -e "s|@REDIS_PUBSUB_PORT@|$REDIS_PUBSUB_PORT|g" \
        -e "s|@S3_PORT@|$S3_PORT|g" \
        -e "s|@CDN_BASE_URL@|$CDN_BASE_URL|g" \
        -e "s|@UD_CERTIFICATE@|$UD_CERTIFICATE|g" \
        -e "s|@ZK_GROUPS_PUBLIC@|$ZK_GROUPS_PUBLIC|g" \
        -e "s|@STORAGE_PORT@|$STORAGE_PORT|g" \
        ${./config-overrides.yml} > "$STATE_DIR/config-overrides.yml"

      # Deep-merge: maps are merged recursively, lists/scalars from the overrides win
      yq eval-all '. as $item ireduce ({}; . * $item)' \
        ${upstreamConfig}/test.yml "$STATE_DIR/config-overrides.yml" > "$STATE_DIR/config.yml"
      # Sections that must be *replaced* rather than merged (their type changes, so upstream's fields would be
      # rejected as unknown properties):
      #  - asnTable: upstream polls an S3 bucket on AWS; use upstream's static in-memory stub (empty table)
      yq -i '.asnTable = {"type": "static", "object": ""}' "$STATE_DIR/config.yml"

      # TURN (1:1 calls): the server only knows Cloudflare's credential API; point it at the local stub
      # (Caddy, below) and hand out our coturn's addresses. URLs per front-door address, UDP and TCP
      # (TCP also works through `adb reverse`).
      TURN_URLS=()
      for ip in $MEDIA_IPS; do
        TURN_URLS+=("turn:$ip:$TURN_PORT" "turn:$ip:$TURN_PORT?transport=tcp")
      done
      TURN_URLS_JSON="$(printf '%s\n' "''${TURN_URLS[@]}" | jq -R . | jq -sc .)"
      TURN_ENDPOINT="http://127.0.0.1:$TURN_CREDENTIALS_PORT/turn-credentials" TURN_URLS_JSON="$TURN_URLS_JSON" \
        yq -i '.turn.cloudflare.endpoint = strenv(TURN_ENDPOINT)
          | .turn.cloudflare.urls = (strenv(TURN_URLS_JSON) | from_json)
          | .turn.cloudflare.urlsWithIps = []
          | .turn.cloudflare.hostname = "localhost"' "$STATE_DIR/config.yml"

      if [[ -f "$STATE_DIR/config.local.yml" ]]; then
        yq -i eval-all '. as $item ireduce ({}; . * $item)' "$STATE_DIR/config.yml" "$STATE_DIR/config.local.yml"
      fi

      # --- storage-service (groups v2, storage sync) ----------------------------------------
      # Both secrets are shared with the chat server, so derive them from its secrets bundle
      secret() { yq ".[\"$1\"]" "$STATE_DIR/secrets.yml"; }
      STORAGE_AUTH_KEY_HEX="$(secret storageService.userAuthenticationTokenSharedSecret | base64 -d | od -An -tx1 -v | tr -d ' \n')"
      ZK_GROUPS_SECRET="$(secret zkConfig-libsignal-0.42.serverSecret)"

      (umask 077
        sed \
          -e "s|@BIND_HOST@|$BIND_HOST|g" \
          -e "s|@BIGTABLE_PORT@|$BIGTABLE_PORT|g" \
          -e "s|@STORAGE_PORT@|$STORAGE_PORT|g" \
          -e "s|@STORAGE_ADMIN_PORT@|$STORAGE_ADMIN_PORT|g" \
          -e "s|@STORAGE_AUTH_KEY_HEX@|$STORAGE_AUTH_KEY_HEX|g" \
          -e "s|@ZK_GROUPS_SECRET@|$ZK_GROUPS_SECRET|g" \
          -e "s|@GROUP_EXTERNAL_SERVICE_SECRET_HEX@|$GROUP_EXTERNAL_SERVICE_SECRET_HEX|g" \
          -e "s|@S3_ACCESS_KEY@|$S3_ACCESS_KEY|g" \
          -e "s|@S3_SECRET_KEY@|$S3_SECRET_KEY|g" \
          ${./storage-config-overrides.yml} > "$STATE_DIR/storage-config-overrides.yml"
        yq eval-all '. as $item ireduce ({}; . * $item)' \
          ${upstreamStorageConfig}/test.yml "$STATE_DIR/storage-config-overrides.yml" > "$STATE_DIR/storage-config.yml"
        if [[ -f "$STATE_DIR/storage-config.local.yml" ]]; then
          yq -i eval-all '. as $item ireduce ({}; . * $item)' "$STATE_DIR/storage-config.yml" "$STATE_DIR/storage-config.local.yml"
        fi
      )

      signal-storage-service server "$STATE_DIR/storage-config.yml" > "$LOG_DIR/storage-service.log" 2>&1 &
      PIDS+=($!)
      wait_for "storage-service" curl -sf -o /dev/null "http://127.0.0.1:$STORAGE_ADMIN_PORT/healthcheck"
      echo "signal-server-stack: storage-service (groups) ready on http://$BIND_HOST:$STORAGE_PORT" >&2

      # --- Signal-Calling-Service (group calls, call links) -----------------------------------
      # Room table in the shared DynamoDB Local
      AWS_ACCESS_KEY_ID=local AWS_SECRET_ACCESS_KEY=local \
        DYNAMODB_ENDPOINT="http://127.0.0.1:$DYNAMODB_PORT" DYNAMODB_REGION=us-west-1 \
        calling_bootstrap_dynamodb > "$LOG_DIR/calling-bootstrap.log" 2>&1

      # SFU: media (ICE, UDP+TCP) on every client-facing address. The backend binds media *and* its
      # (unauthenticated) signaling port to one address; the frontend reaches signaling on loopback, so
      # anything but a pure-localhost setup binds 0.0.0.0 and relies on the firewall to keep
      # $CALLING_BACKEND_PORT private (only $CALLING_MEDIA_PORT has to be reachable).
      CALLING_ICE_ARGS=()
      for ip in $MEDIA_IPS; do CALLING_ICE_ARGS+=(--ice-candidate-ip "$ip"); done
      if [[ "$TLS_BIND" == 127.0.0.1 && "$MEDIA_IPS" == 127.0.0.1 ]]; then
        CALLING_BINDING_IP=127.0.0.1
      else
        CALLING_BINDING_IP=0.0.0.0
      fi
      calling_backend \
        --binding-ip "$CALLING_BINDING_IP" \
        "''${CALLING_ICE_ARGS[@]}" \
        --ice-candidate-port "$CALLING_MEDIA_PORT" \
        --ice-candidate-port-tcp "$CALLING_MEDIA_PORT" \
        --signaling-ip 127.0.0.1 \
        --signaling-port "$CALLING_BACKEND_PORT" \
        --max-clients-per-call 50 \
        --approved-users-persistence-url "http://127.0.0.1:$CALLING_FRONTEND_INTERNAL_PORT/v1/call-link-approvals" \
        --remove-call-records-base-url "http://127.0.0.1:$CALLING_FRONTEND_INTERNAL_PORT/v2/conference" \
        --endorsement-secret "$ZK_GROUPS_SECRET" \
        > "$LOG_DIR/calling-backend.log" 2>&1 &
      PIDS+=($!)
      wait_for "calling backend (SFU)" bash -c "exec 3<>/dev/tcp/127.0.0.1/$CALLING_BACKEND_PORT"

      # Frontend: group credentials are HMACs from storage-service (shared group external-service secret),
      # call link credentials are issued by the chat server (calling zkgroup params)
      CALLING_BACKEND_SIGNALING_PORT="$CALLING_BACKEND_PORT" \
      calling_frontend \
        --server-ip 127.0.0.1 \
        --server-port "$CALLING_FRONTEND_PORT" \
        --internal-api-ip 127.0.0.1 \
        --internal-api-port "$CALLING_FRONTEND_INTERNAL_PORT" \
        --region selfhost \
        --authentication-key "$GROUP_EXTERNAL_SERVICE_SECRET_HEX" \
        --zkparams "$(secret callingZkConfigV101.serverSecret)" \
        --old-zkparams "$(secret callingZkConfigPreV101.serverSecret)" \
        --version 144 \
        --max-clients-per-call 50 \
        --cleanup-interval-ms 10000 \
        --regional-url-template "https://sfu.$DOMAIN:$TLS_PORT" \
        --calling-server-url "http://127.0.0.1:$CALLING_BACKEND_PORT" \
        --storage-table Rooms \
        --storage-region us-west-1 \
        --storage-endpoint "http://127.0.0.1:$DYNAMODB_PORT" \
        > "$LOG_DIR/calling-frontend.log" 2>&1 &
      PIDS+=($!)
      wait_for "calling frontend" bash -c "exec 3<>/dev/tcp/127.0.0.1/$CALLING_FRONTEND_PORT"
      echo "signal-server-stack: calling service ready (SFU media on ''${MEDIA_IPS// /,}:$CALLING_MEDIA_PORT udp+tcp)" >&2

      # --- TLS front door (Caddy) --------------------------------------------------------------
      # The leaf certificate is re-issued from the persistent CA on every start, so SAN changes apply.
      TLS_DIR="$STATE_DIR/tls"
      SANS="DNS:$DOMAIN,DNS:*.$DOMAIN,IP:127.0.0.1,IP:10.0.2.2''${TLS_EXTRA_SANS:+,$TLS_EXTRA_SANS}"
      (umask 077
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=*.$DOMAIN" \
          -keyout "$TLS_DIR/server.key" -out "$TLS_DIR/server.csr" 2>/dev/null
        printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\n' \
          "$SANS" > "$TLS_DIR/server.ext"
        openssl x509 -req -in "$TLS_DIR/server.csr" -CA "$TLS_DIR/ca.pem" -CAkey "$TLS_DIR/ca.key" \
          -CAcreateserial -days 397 -extfile "$TLS_DIR/server.ext" -out "$TLS_DIR/server.crt" 2>/dev/null
        cat "$TLS_DIR/server.crt" "$TLS_DIR/ca.pem" > "$TLS_DIR/server-chain.pem"
      )

      # --- TURN relay (coturn) ---------------------------------------------------------------
      # Static long-term credentials, generated once per state dir
      TURN_DIR="$STATE_DIR/turn"
      mkdir -p "$TURN_DIR"
      if [[ ! -f "$TURN_DIR/password" ]]; then
        (umask 077; openssl rand -hex 16 > "$TURN_DIR/password")
      fi
      TURN_PASSWORD="$(cat "$TURN_DIR/password")"
      TURN_CREDENTIALS_JSON="$(jq -cn --arg p "$TURN_PASSWORD" --argjson urls "$TURN_URLS_JSON" \
        '{iceServers: {username: "signal", credential: $p, urls: $urls}}')"
      (umask 077
        {
          echo "listening-port=$TURN_PORT"
          for ip in $TLS_BIND; do [[ "$ip" == 0.0.0.0 ]] || echo "listening-ip=$ip"; done
          # Relay allocations live on loopback: both call parties use this TURN server, so they meet
          # there whatever network they are on (NAT, Waydroid bridge, adb reverse), and only the TURN
          # port has to be reachable. Peers are therefore restricted to loopback UDP: no TCP relaying
          # (which could reach Redis, DynamoDB, ... on 127.0.0.1) and no other networks.
          echo "relay-ip=127.0.0.1"
          echo "allow-loopback-peers"
          echo "no-tcp-relay"
          echo "no-multicast-peers"
          echo "denied-peer-ip=0.0.0.0-126.255.255.255"
          echo "denied-peer-ip=128.0.0.0-255.255.255.255"
          echo "denied-peer-ip=::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"
          echo "min-port=$TURN_RELAY_MIN_PORT"
          echo "max-port=$TURN_RELAY_MAX_PORT"
          echo "lt-cred-mech"
          echo "user=signal:$TURN_PASSWORD"
          echo "realm=$DOMAIN"
          echo "fingerprint"
          echo "no-tls"
          echo "no-dtls"
          echo "no-cli"
          echo "no-software-attribute"
          echo "pidfile=$TURN_DIR/turnserver.pid"
          echo "log-file=$LOG_DIR/coturn.log"
          echo "simple-log"
        } > "$TURN_DIR/turnserver.conf"
      )
      turnserver -c "$TURN_DIR/turnserver.conf" > /dev/null 2>&1 &
      PIDS+=($!)
      TURN_CHECK_IP="''${TLS_BIND%% *}"
      [[ "$TURN_CHECK_IP" != 0.0.0.0 ]] || TURN_CHECK_IP=127.0.0.1
      wait_for "TURN relay (coturn)" bash -c "exec 3<>/dev/tcp/$TURN_CHECK_IP/$TURN_PORT"
      echo "signal-server-stack: TURN relay on ''${TURN_URLS[*]}" >&2

      cat > "$STATE_DIR/Caddyfile" <<CADDY
      {
        admin off
        auto_https off
        storage file_system $STATE_DIR/caddy
        servers {
          protocols h1 h2
        }
      }

      (tls_common) {
        bind $TLS_BIND
        tls $TLS_DIR/server-chain.pem $TLS_DIR/server.key
      }

      chat.$DOMAIN:$TLS_PORT {
        import tls_common
        # stubbed registration captcha (see STUBS.md)
        handle /captcha* {
          rewrite * /captcha.html
          root * ${./tls}
          file_server
        }
        handle {
          reverse_proxy 127.0.0.1:$HTTP_PORT
        }
      }

      storage.$DOMAIN:$TLS_PORT {
        import tls_common
        reverse_proxy 127.0.0.1:$STORAGE_PORT
      }

      cdn.$DOMAIN:$TLS_PORT {
        import tls_common
        rewrite * /cdn{uri}
        reverse_proxy 127.0.0.1:$S3_PORT
      }

      sfu.$DOMAIN:$TLS_PORT {
        import tls_common
        reverse_proxy 127.0.0.1:$CALLING_FRONTEND_PORT
      }

      # stand-in for Cloudflare's TURN credentials API (STUB: static coturn credentials, see STUBS.md)
      http://127.0.0.1:$TURN_CREDENTIALS_PORT {
        bind 127.0.0.1
        handle /turn-credentials {
          header Content-Type application/json
          respond \`$TURN_CREDENTIALS_JSON\` 201
        }
        respond 404
      }
      CADDY

      # keep Caddy's autosave/data inside the state dir instead of ~/.config, ~/.local/share
      XDG_CONFIG_HOME="$STATE_DIR/caddy" XDG_DATA_HOME="$STATE_DIR/caddy" \
        caddy run --adapter caddyfile --config "$STATE_DIR/Caddyfile" > "$LOG_DIR/caddy.log" 2>&1 &
      PIDS+=($!)
      wait_for "TLS front door (caddy)" bash -c "exec 3<>/dev/tcp/127.0.0.1/$TLS_PORT"
      echo "signal-server-stack: TLS front door on https://{chat,storage,cdn,sfu}.$DOMAIN:$TLS_PORT (CA: $TLS_DIR/ca.pem)" >&2

      # --- client description ----------------------------------------------------------------
      write_deployment_json "$STATE_DIR/deployment.json"
      chmod 644 "$STATE_DIR/deployment.json"
      echo "signal-server-stack: client description for this server: $STATE_DIR/deployment.json" >&2
      ${
        if deploymentFile == null then
          ''
            echo "signal-server-stack: the flake has no deployment/deployment.json; to build clients run: nix run .#export-client-config" >&2
          ''
        else
          ''
            # compare what makes clients compatible (keys, CA, names); pinned addresses may differ per build
            compat='del(.staticIpv4)'
            if [[ "$(jq -S "$compat" "$STATE_DIR/deployment.json")" != "$(jq -S "$compat" ${deploymentFile})" ]]; then
              echo "signal-server-stack: WARNING: the flake's deployment/deployment.json does not describe this server." >&2
              echo "signal-server-stack: WARNING: clients built from it won't work here. Run: nix run .#export-client-config" >&2
            fi
          ''
      }

      # --- Signal server ---------------------------------------------------------------------
      echo "signal-server-stack: starting Signal server on http://$BIND_HOST:$HTTP_PORT (logs: stdout)" >&2
      SIGNAL_SERVER_JAVA_OPTS="-Dsecrets.bundle.filename=$STATE_DIR/secrets.yml ''${SIGNAL_SERVER_JAVA_OPTS:-}" \
        signal-server server "$STATE_DIR/config.yml" &
      PIDS+=($!)
      # Stop everything as soon as any component exits (a supervisor such as systemd restarts the stack)
      wait -n "''${PIDS[@]}" || true
      echo "signal-server-stack: a component exited unexpectedly; stopping the stack (logs: $LOG_DIR)" >&2
      exit 1
    '';
  };
  # Writes the *public* values a custom client build needs (no secrets) to a JSON file that the
  # client derivations (desktop/, android/) read. Re-run after `signal-server-init --force`.
  signal-server-export-client-config = writeShellApplication {
    name = "signal-server-export-client-config";
    # the shared defaults block defines more variables than this script needs
    excludeShellChecks = [ "SC2034" ];
    runtimeInputs = [
      jq
      coreutils
    ];
    text = ''
      ${defaults}
      ${writeDeploymentJson}
      OUT="''${1:-$PWD/deployment/deployment.json}"
      write_deployment_json "$OUT"
      echo "signal-server-export-client-config: wrote $OUT (public values only)" >&2
      echo "signal-server-export-client-config: pinned addresses: $(jq -c .staticIpv4 "$OUT") ([] = DNS)" >&2
    '';
  };

  signal-server-smoketest = writeShellApplication {
    name = "signal-server-smoketest";
    runtimeInputs = [ signal-server ];
    text = ''
      # Runs nix/smoketest/SmokeTest.java (Java source launcher) against $SIGNAL_URL (default http://127.0.0.1:8080)
      # and $SIGNAL_STORAGE_URL (default http://127.0.0.1:8090). The group test needs the zkgroup public params,
      # read from the state directory.
      STATE_DIR="''${SIGNAL_STATE_DIR:-''${XDG_STATE_HOME:-$HOME/.local/state}/signal-server}"
      if [[ -z "''${ZKGROUP_SERVER_PUBLIC_PARAMS:-}" && -f "$STATE_DIR/client-parameters.env" ]]; then
        # shellcheck disable=SC1091
        source "$STATE_DIR/client-parameters.env"
        export ZKGROUP_SERVER_PUBLIC_PARAMS
      fi
      # storage-service's generated GroupProtos classes
      export SIGNAL_SERVER_EXTRA_CLASSPATH="${signal-storage-service}/share/signal-storage-service/lib/StorageService-${signal-storage-service.version}.jar"
      exec signal-server-java ${./smoketest/SmokeTest.java} "$@"
    '';
  };
in
{
  inherit
    signal-server-init
    signal-server-stack
    signal-server-smoketest
    signal-server-export-client-config
    ;
}
