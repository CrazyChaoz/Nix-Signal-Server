# signal-android-install: sign the self-hosted APK with a local key and (optionally) install it.
#
#   signal-android-install                 only sign the deployment's build
#   signal-android-install --adb [SERIAL]  install the deployment's build (deployment/deployment.json)
#                                          on a phone/emulator; it reaches the server over the network
#   signal-android-install --usb [SERIAL]  development: server on this machine, phone on USB. Installs
#                                          the 127.0.0.1 build and sets up `adb reverse`
#   signal-android-install --waydroid      development: install into Waydroid (server via waydroid0)
#   signal-android-install --reverse [SERIAL]  USB phone: only (re)create the `adb reverse` forwards for
#                                          the server, TURN and group call media. Needed again after every
#                                          replug or adb server restart (the app then can't send anything)
#
# The signing key is created on first use in $STATE_DIR/android/ (outside the flake and the Nix store).
# Keep it: Android only accepts updates signed with the same key.
{
  pkgs,
  apk, # signal-android-selfhost (the deployment's addresses)
  apkUsb, # same app, pinned to 127.0.0.1 (USB + adb reverse)
  apkWaydroid, # same app, pinned to the Waydroid host address
  tlsPort,
  turnPort ? 3478, # coturn in signal-server-stack (SIGNAL_TURN_PORT)
  callingMediaPort ? 10000, # group call SFU media (SIGNAL_CALLING_MEDIA_PORT), ICE over TCP via adb reverse
  android-sdk-root,
  buildToolsVersion,
  jdk17,
}:

pkgs.writeShellApplication {
  name = "signal-android-install";
  runtimeInputs = [
    jdk17
    pkgs.coreutils
  ];
  text = ''
    STATE_DIR="''${SIGNAL_STATE_DIR:-''${XDG_STATE_HOME:-$HOME/.local/state}/signal-server}"
    dir="$STATE_DIR/android"
    key="$dir/signing.p12"
    adb=${android-sdk-root}/platform-tools/adb
    mkdir -p "$dir"
    chmod 700 "$dir"

    if [ ! -f "$key" ]; then
      echo "creating APK signing key $key"
      # password file next to the key: this is a test deployment key, protected by file permissions
      head -c 24 /dev/urandom | base64 > "$dir/signing.pass"
      chmod 600 "$dir/signing.pass"
      keytool -genkeypair -keystore "$key" -storetype PKCS12 -storepass:file "$dir/signing.pass" \
        -alias selfhost -keyalg EC -groupname secp256r1 -validity 10000 \
        -dname "CN=Signal self-hosted test build"
      chmod 600 "$key"
    fi

    sign() { # <unsigned apk dir> <output>
      ${android-sdk-root}/build-tools/${buildToolsVersion}/apksigner sign \
        --ks "$key" --ks-pass "file:$dir/signing.pass" --ks-key-alias selfhost \
        --out "$2" "$1"/*-unsigned.apk
      rm -f "$2.idsig"
      echo "signed: $2"
    }

    mode="''${1:-}"
    serial=()
    if [ -n "''${2:-}" ]; then serial=(-s "$2"); fi

    reverse() {
      for port in ${toString tlsPort} ${toString turnPort} ${toString callingMediaPort}; do
        "$adb" "''${serial[@]}" reverse "tcp:$port" "tcp:$port" > /dev/null
      done
      echo "phone's 127.0.0.1:${toString tlsPort} (server), :${toString turnPort} (TURN) and :${toString callingMediaPort} (group call media) forward to this host over TCP"
    }

    case "$mode" in
      --reverse)
        reverse ;;
      --usb)
        out="$dir/signal-android-selfhost-usb.apk"
        sign ${apkUsb} "$out"
        "$adb" "''${serial[@]}" install -r "$out"
        reverse ;;
      --waydroid)
        out="$dir/signal-android-selfhost-waydroid.apk"
        sign ${apkWaydroid} "$out"
        waydroid app install "$out"
        echo "installed into Waydroid" ;;
      --adb)
        out="$dir/signal-android-selfhost.apk"
        sign ${apk} "$out"
        "$adb" "''${serial[@]}" install -r "$out" ;;
      "")
        sign ${apk} "$dir/signal-android-selfhost.apk"
        echo "install with: $0 --adb [SERIAL] | --usb [SERIAL] | --waydroid | --reverse [SERIAL]" ;;
      *) echo "unknown option: $mode" >&2; exit 1 ;;
    esac
  '';
}
