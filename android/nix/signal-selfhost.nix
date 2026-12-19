# Signal-Android 8.9.1 for the self-hosted server: the reproducible upstream build (signal-build.nix,
# untouched) with
#
#  - android/0001-signal-android-selfhost.patch (app id, server URLs/keys as @PLACEHOLDERS@, libsignal-net
#    Network.CustomEnvironment, hosts-file style DNS, restricted ABIs)
#  - placeholders filled from deployment/deployment.json (public values only)
#  - res/raw/whisper.store (BKS trust store) replaced by one holding only the deployment's CA
#  - org.signal:libsignal-{android,client}:0.92.2 in the offline Maven repo replaced by our rebuilds
#
# Output: an UNSIGNED universal APK (sign it with `nix run .#signal-android-install`).
{
  lib,
  pkgs,
  signal-android, # android/nix/signal-build.nix result
  libsignal-android, # android/nix/libsignal-android.nix result
  deployment,
  jdk17,
  appId ? "at.jku.ins.signal",
  appName ? "Signal INS",
  # Addresses the app uses for every server host name instead of DNS ([] = DNS). Default: the
  # deployment's. Development variants override it (Waydroid: 192.168.240.1, emulator: 10.0.2.2).
  staticIpv4 ? deployment.staticIpv4,
  # The server's captcha check is a stub (no-op client); the app submits this result without showing a
  # captcha page. Set to an https:// URL to load a real captcha page in the WebView instead.
  captchaUrl ? "signalcaptcha://noop.noop.registration.noop",
}:

let
  version = signal-android.version;
  libsignalVersion = libsignal-android.version;
  upstream = signal-android.built-apk;

  port = deployment.tlsPort;
  url = host: "https://${host}${lib.optionalString (port != 443) ":${toString port}"}";
  javaStringArray = xs: "new String[]{${lib.concatMapStringsSep "," (x: ''"${x}"'') xs}}";

  # --- Maven repo with our libsignal --------------------------------------------------------------------
  mavenRepo =
    pkgs.runCommand "maven-repo-selfhost"
      {
        nativeBuildInputs = [ pkgs.jq ];
      }
      ''
        mkdir -p $out
        # symlink everything, then replace the two libsignal 0.92.2 artifacts by real files
        cp -rs ${signal-android.maven-repo}/. $out/
        chmod -R u+w $out

        replace() { # <group path> <artifact> <file in repo> <new file>
          dir=$out/$1/$2/${libsignalVersion}
          rm -f "$dir/$3"
          cp "$4" "$dir/$3"
          module="$dir/$2-${libsignalVersion}.module"
          orig=$(readlink -f "$module")
          rm -f "$module"
          # Gradle module metadata lists size and checksums of each file
          jq --arg name "$3" \
             --argjson size "$(stat -c %s "$4")" \
             --arg sha512 "$(sha512sum "$4" | cut -d' ' -f1)" \
             --arg sha256 "$(sha256sum "$4" | cut -d' ' -f1)" \
             --arg sha1 "$(sha1sum "$4" | cut -d' ' -f1)" \
             --arg md5 "$(md5sum "$4" | cut -d' ' -f1)" \
             '(.variants[].files[]? | select(.name == $name)) |= (.size = $size | .sha512 = $sha512 | .sha256 = $sha256 | .sha1 = $sha1 | .md5 = $md5)' \
             "$orig" > "$module"
          grep -q "$(sha256sum "$4" | cut -d' ' -f1)" "$module"
        }

        replace org/signal libsignal-android libsignal-android-${libsignalVersion}.aar \
          ${libsignal-android.aar}/libsignal-android-${libsignalVersion}.aar
        replace org/signal libsignal-client libsignal-client-${libsignalVersion}.jar \
          ${libsignal-android.clientJar}/libsignal-client-${libsignalVersion}.jar
      '';

  gradleInitScript = signal-android.mavenRepositoryToGradleInitScript mavenRepo;

  # --- trust store ---------------------------------------------------------------------------------------
  caPem = pkgs.writeText "selfhost-ca.pem" deployment.certificateAuthorityPem;
  bcprov = "${signal-android.maven-repo}/org/bouncycastle/bcprov-jdk18on/1.80/bcprov-jdk18on-1.80.jar";

  trustStore =
    pkgs.runCommand "whisper.store"
      {
        nativeBuildInputs = [ jdk17 ];
      }
      ''
        keytool -importcert -noprompt -alias selfhost-ca -file ${caPem} \
          -keystore $out -storetype BKS -storepass whisper \
          -providerclass org.bouncycastle.jce.provider.BouncyCastleProvider -providerpath ${bcprov}
        keytool -list -keystore $out -storetype BKS -storepass whisper \
          -providerclass org.bouncycastle.jce.provider.BouncyCastleProvider -providerpath ${bcprov} \
          | grep -q selfhost-ca
      '';

  caDerBase64 = builtins.readFile (
    pkgs.runCommand "selfhost-ca.der.b64" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      openssl x509 -in ${caPem} -outform DER | base64 -w0 > $out
    ''
  );

  ips = javaStringArray staticIpv4;
  staticIpsGradle = pkgs.writeText "static-ips.gradle.kts" (
    lib.concatMapStrings (k: ''rootProject.extra["${k}"] = """${ips}"""'' + "\n") [
      "service_ips"
      "storage_ips"
      "cdn_ips"
      "cdn2_ips"
      "cdn3_ips"
      "sfu_ips"
      "content_proxy_ips"
      "svr2_ips"
      "cdsi_ips"
    ]
  );

  abis = lib.concatMapStringsSep ", " (a: ''"${a}"'') libsignal-android.abis;

  # libsignal 0.92 predates the v101 call link credentials: the chat server issues this client's call
  # link credentials with the pre-v101 calling key, so the app must verify them with those params.
  callingParams =
    assert lib.assertMsg (lib.versionOlder libsignalVersion "0.101.0")
      "libsignal ${libsignalVersion} uses v101 call link credentials; use genericServerPublicParamsCalling";
    deployment.genericServerPublicParamsCallingPreV101
      or (throw "deployment.json lacks genericServerPublicParamsCallingPreV101: re-run `nix run .#export-client-config`");
in
assert lib.assertMsg (
  builtins.replaceStrings [ "-I ${signal-android.gradleInitScript}" ] [ "" ] upstream.buildPhase
  != upstream.buildPhase
) "signal-android-selfhost: upstream buildPhase no longer uses the maven-fetcher init script";
upstream.overrideAttrs (old: {
  pname = "signal-android-selfhost";

  patches = (old.patches or [ ]) ++ [ ../0001-signal-android-selfhost.patch ];

  postPatch = (old.postPatch or "") + ''
    substituteInPlace app/build.gradle.kts \
      --replace-fail '@SELFHOST_APP_ID@' '${appId}' \
      --replace-fail '@SELFHOST_CHAT_URL@' '${url deployment.hosts.chat}' \
      --replace-fail '@SELFHOST_STORAGE_URL@' '${url deployment.hosts.storage}' \
      --replace-fail '@SELFHOST_CDN_URL@' '${url deployment.hosts.cdn}' \
      --replace-fail '@SELFHOST_SFU_URL@' '${
        url (deployment.hosts.sfu or "sfu.${deployment.domain}")
      }' \
      --replace-fail '@SELFHOST_CHAT_HOST@' '${deployment.hosts.chat}' \
      --replace-fail '@SELFHOST_PORT@' '${toString port}' \
      --replace-fail '@SELFHOST_CA_DER_BASE64@' '${caDerBase64}' \
      --replace-fail '@SELFHOST_TRUST_ROOT@' '${deployment.unidentifiedSenderTrustRoot}' \
      --replace-fail '@SELFHOST_ZKGROUP_PARAMS@' '${deployment.zkgroupServerPublicParams}' \
      --replace-fail '@SELFHOST_GENERIC_PARAMS_CALLING@' '${callingParams}' \
      --replace-fail '@SELFHOST_GENERIC_PARAMS_CHAT@' '${deployment.genericServerPublicParamsChat}' \
      --replace-fail '@SELFHOST_CAPTCHA_URL@' '${captchaUrl}' \
      --replace-fail '@SELFHOST_ABIS@' '${abis}'
    ! grep -n '@SELFHOST_' app/build.gradle.kts

    cp ${staticIpsGradle} app/static-ips.gradle.kts
    install -m644 ${trustStore} app/src/main/res/raw/whisper.store

    # launcher label (app_name is also set in some translations)
    grep -rl '<string name="app_name"' app/src/main/res | xargs sed -i \
      's#<string name="app_name"\([^>]*\)>[^<]*</string>#<string name="app_name"\1>${appName}</string>#'
  '';

  # same gradle invocation, offline repo with our libsignal
  buildPhase =
    builtins.replaceStrings [ "-I ${signal-android.gradleInitScript}" ] [ "-I ${gradleInitScript}" ]
      old.buildPhase;

  installPhase = ''
    mkdir -p $out
    cp app/build/outputs/apk/githubProd/release/Signal-Android-github-prod-universal-release-unsigned-${version}.apk \
      $out/signal-android-selfhost-${version}-unsigned.apk
  '';

  passthru = (old.passthru or { }) // {
    inherit mavenRepo trustStore gradleInitScript;
  };
})
