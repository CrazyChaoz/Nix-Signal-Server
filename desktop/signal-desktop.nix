# nixpkgs' signal-desktop (built from source), adapted to a self-hosted server:
#
#  - libsignal-client 0.106.2 rebuilt with desktop/libsignal/*.patch ("custom server" environments for
#    libsignal-net), both the native module (prebuilds/) and the compiled JS/TS API (dist/)
#  - desktop/0001-signal-desktop-selfhost.patch: custom libsignal-net environment for non-Signal server
#    URLs, pinned DNS entries, standalone registration menu
#  - desktop/0002-no-build-expiry.patch: no build-date expiry (nixpkgs pins the build date to the
#    release date, so every build would stop working 30-90 days after the release); the server can
#    still expire clients via remote config
#  - config/production.json (merged) + build/dns-fallback.json generated from the deployment description
#    written by `signal-server-export-client-config` (public values only)
{
  lib,
  pkgs,
  deployment, # attrset parsed from deployment/deployment.json
}:

let
  sdDir = "${pkgs.path}/pkgs/by-name/si/signal-desktop";

  # Identical to the libsignal-node nixpkgs builds inside signal-desktop's `let` (same file, same args),
  # so its store path can be found and swapped in signal-desktop's preBuild.
  libsignal-node-upstream = pkgs.callPackage "${sdDir}/libsignal-node.nix" {
    nodejs = pkgs.nodejs_24;
  };

  libsignal-node = libsignal-node-upstream.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./libsignal/0001-custom-environment-0.106.2.patch ];
    # also compile the (patched) TypeScript API; Signal-Desktop otherwise uses the npm tarball's dist/
    postBuild = (old.postBuild or "") + ''
      pushd node
      npm run tsc
      test -f dist/net.js
      grep -q ConnectionManager_new_custom dist/net.js
      popd
    '';
    postInstall = (old.postInstall or "") + ''
      cp -r node/dist $out/dist
    '';
  });

  url =
    host:
    "https://${host}${
      lib.optionalString (deployment.tlsPort != 443) ":${toString deployment.tlsPort}"
    }";
  chatUrl = url deployment.hosts.chat;

  localProductionConfig = pkgs.writeText "local-production.json" (
    builtins.toJSON {
      serverUrl = chatUrl;
      storageUrl = url deployment.hosts.storage;
      # group calls / call links (Signal-Calling-Service in the stack)
      sfuUrl = url (deployment.hosts.sfu or "sfu.${deployment.domain}") + "/";
      cdn = {
        "0" = url deployment.hosts.cdn;
        "2" = url deployment.hosts.cdn;
        "3" = url deployment.hosts.cdn;
      };
      # stubbed captcha page served by the stack's TLS front door (nix/tls/captcha.html)
      challengeUrl = "${chatUrl}/captcha/challenge/generate.html";
      registrationChallengeUrl = "${chatUrl}/captcha/registration/generate.html";
      certificateAuthority = deployment.certificateAuthorityPem;
      serverTrustRoots = [ deployment.unidentifiedSenderTrustRoot ];
      serverPublicParams = deployment.zkgroupServerPublicParams;
      genericServerPublicParams = deployment.genericServerPublicParamsCalling;
      backupServerPublicParams = deployment.genericServerPublicParamsChat;
      updatesEnabled = false;
    }
  );

  # Pinned addresses (used instead of DNS). No addresses: no entries, i.e. normal DNS.
  dnsFallback = pkgs.writeText "dns-fallback.json" (
    builtins.toJSON (
      lib.optionals (deployment.staticIpv4 != [ ]) (
        map (host: {
          domain = host;
          endpoints = map (address: {
            family = "ipv4";
            inherit address;
          }) deployment.staticIpv4;
        }) (builtins.attrValues deployment.hosts)
      )
    )
  );

  upstreamPrebuilds = "${libsignal-node-upstream}/lib";

  unwrapped = pkgs.signal-desktop.overrideAttrs (old: {

    patches = (old.patches or [ ]) ++ [
      ./0001-signal-desktop-selfhost.patch
      ./0002-no-build-expiry.patch
    ];

    # scripts/get-expire-time.mjs (re)writes config/local-production.json during the build, so our
    # values are merged into config/production.json (loaded right before it by node-config).
    postPatch = (old.postPatch or "") + ''
      ${pkgs.jq}/bin/jq -s '.[0] * .[1]' config/production.json ${localProductionConfig} > config/production.json.new
      mv config/production.json.new config/production.json
      install -m644 ${dnsFallback} build/dns-fallback.json
    '';

    preBuild =
      assert lib.assertMsg
        (builtins.replaceStrings [ upstreamPrebuilds ] [ "" ] old.preBuild != old.preBuild)
        "signal-desktop-selfhost: nixpkgs no longer copies ${upstreamPrebuilds}; update desktop/signal-desktop.nix";
      builtins.replaceStrings [ upstreamPrebuilds ] [ "${libsignal-node}/lib" ] old.preBuild
      + ''
        # patched libsignal-client JS API (Net customServer option)
        rm -rf node_modules/@signalapp/libsignal-client/dist
        cp -r ${libsignal-node}/dist node_modules/@signalapp/libsignal-client/dist
      '';

    passthru = (old.passthru or { }) // {
      inherit libsignal-node localProductionConfig dnsFallback;
    };

    meta = old.meta // {
      description = "Signal Desktop for the self-hosted server at ${chatUrl}";
    };
  });
in
# Never touch a regular Signal Desktop profile (~/.config/Signal): default to a separate one.
pkgs.symlinkJoin {
  name = "signal-desktop-selfhost-${unwrapped.version}";
  paths = [ unwrapped ];
  nativeBuildInputs = [ pkgs.makeWrapper ];
  postBuild = ''
    rm $out/bin/signal-desktop
    makeWrapper ${unwrapped}/bin/signal-desktop $out/bin/signal-desktop \
      --run 'case " $* " in *" --user-data-dir"*) ;; *) set -- --user-data-dir="''${SIGNAL_SELFHOST_PROFILE:-''${XDG_CONFIG_HOME:-$HOME/.config}/Signal-selfhost}" "$@" ;; esac'
  '';
  passthru = unwrapped.passthru // {
    inherit unwrapped;
  };
  inherit (unwrapped) meta version;
}
