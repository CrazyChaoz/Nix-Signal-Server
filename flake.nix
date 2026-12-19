{
  description = "Self-contained Signal-Server for local/self-hosted experimentation (external services stubbed)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    signal-server-src = {
      url = "github:signalapp/Signal-Server/v20261120.0.0";
      flake = false;
    };

    # Groups v2 + storage sync. Pinned to a main-branch commit: the latest tag (v20260713.0.2) is four months
    # older than the chat server release above.
    storage-service-src = {
      url = "github:signalapp/storage-service/88085fb4231808414c96d6bb33d8b396fab730ff";
      flake = false;
    };

    # Persistent (sqlite) Bigtable emulator for storage-service
    little-bigtable-src = {
      url = "github:bitly/little_bigtable/ff9c537396f82c6b51c01953dd5ad2f0761330cd";
      flake = false;
    };
    # Group calls / call links (SFU + frontend)
    signal-calling-service-src = {
      url = "github:signalapp/Signal-Calling-Service/v144";
      flake = false;
    };

    # --- Signal Android client (android/) -------------------------------------------------------------------
    # Pins copied from ieee-2027-artifacts/equivalence so the client build evaluates to the same derivations
    # as the verified reproducible build (`.#signal-android-upstream-apk`).
    android-nixpkgs.url = "github:NixOS/nixpkgs/d233902339c02a9c334e7e593de68855ad26c4cb"; # SDK/NDK, tooling
    gradle813-nixpkgs.url = "github:NixOS/nixpkgs/2d72e0e3ee5ef4b7b978e353cc59b45eabf7b12a"; # Gradle 8.13
    jdk17-old-nixpkgs.url = "github:NixOS/nixpkgs/3292b1e79b01d45673fc3edd1f57f26bcbddb58b"; # OpenJDK 17.0.7

    # libsignal, rebuilt with android/libsignal/*.patch (custom chat server environments)
    libsignal-src = {
      url = "github:signalapp/libsignal/v0.92.2";
      flake = false;
    };
    # Rust toolchain pinned to libsignal's rust-toolchain file (nightly-2026-03-23)
    rust-overlay = {
      url = "github:oxalica/rust-overlay/67021b279bfffe654a0201ede805748a255ae5a7";
      inputs.nixpkgs.follows = "android-nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      signal-server-src,
      storage-service-src,
      little-bigtable-src,
      signal-calling-service-src,
      android-nixpkgs,
      gradle813-nixpkgs,
      jdk17-old-nixpkgs,
      libsignal-src,
      rust-overlay,
    }:
    let
      # ---- Settings for the client apps you build from this repo --------------------------------------
      # Which server they talk to comes from deployment/deployment.json (see README, "Deploying").
      # Changing the Android app id makes it a different app (fresh install, no data migration).
      androidApp = {
        id = "at.jku.ins.signal";
        name = "Signal INS";
      };
      # ---------------------------------------------------------------------------------------------

      system = "x86_64-linux";
      version = "20261120.0.0";

      pkgs = import nixpkgs {
        inherit system;
        # DynamoDB Local is distributed by AWS under a non-free license
        config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs.lib.getName pkg) [ "dynamodb-local" ];
      };

      signal-server = pkgs.callPackage ./nix/package.nix {
        src = signal-server-src;
        inherit version;
      };

      signal-storage-service = pkgs.callPackage ./nix/storage-service.nix {
        inherit signal-server;
        src = storage-service-src;
        version = "20261117.0.0-88085fb";
      };

      little-bigtable = pkgs.callPackage ./nix/little-bigtable.nix {
        src = little-bigtable-src;
      };

      signal-calling-service = pkgs.callPackage ./nix/calling-service.nix {
        src = signal-calling-service-src;
        version = "144";
      };

      stack = pkgs.callPackage ./nix/stack.nix {
        inherit
          signal-server
          signal-storage-service
          little-bigtable
          signal-calling-service
          ;
        deploymentFile = if builtins.pathExists deploymentFile then deploymentFile else null;
      };

      androidPkgs = import android-nixpkgs {
        inherit system;
        config.allowUnfree = true; # Android SDK/NDK licenses
      };

      # Signal Android client build, as copied from the reproducible-build artifact
      signal-android = import ./android/nix/signal-build.nix {
        inherit system;
        pkgs = androidPkgs;
        inputs = {
          # same store path name ("source") as in the artifact flake, so derivations stay identical
          maven-fetcher = builtins.path {
            path = ./android/vendor/maven-fetcher;
            name = "source";
          };
        };
        gradle = (import gradle813-nixpkgs { inherit system; }).gradle;
        # Signal's reproducible-build image uses OpenJDK 17.0.7 (apt snapshot 2023-06-22)
        jdk17 = (import jdk17-old-nixpkgs { inherit system; }).jdk17;
      };

      # libsignal with runtime-configurable chat servers (android/libsignal/*.patch)
      libsignal-android = import ./android/nix/libsignal-android.nix {
        inherit (androidPkgs) lib;
        pkgs = androidPkgs;
        rust-bin = rust-overlay.lib.mkRustBin { } androidPkgs;
        inherit libsignal-src;
        inherit (signal-android) android-sdk-root;
        ndkVersion = builtins.head signal-android.android.versions.ndk;
      };

      # Public client-side description of a deployment (signal-server-export-client-config)
      deploymentFile = ./deployment/deployment.json;
      deployment =
        if builtins.pathExists deploymentFile then
          builtins.fromJSON (builtins.readFile deploymentFile)
        else
          throw "deployment/deployment.json is missing: start the stack once (nix run .), then run `nix run .#export-client-config`";

      # Signal Android for the self-hosted server (unsigned APK) + signing/installing helper
      mkSignalAndroid =
        args:
        import ./android/nix/signal-selfhost.nix (
          {
            inherit (androidPkgs) lib;
            pkgs = androidPkgs;
            inherit signal-android libsignal-android deployment;
            jdk17 = (import jdk17-old-nixpkgs { inherit system; }).jdk17;
            appId = androidApp.id;
            appName = androidApp.name;
          }
          // args
        );
      # the deployment's addresses (or DNS)
      signal-android-selfhost = mkSignalAndroid { };
      # development: server on this machine, phone on USB (`adb reverse`)
      signal-android-selfhost-usb = mkSignalAndroid { staticIpv4 = [ "127.0.0.1" ]; };
      # development: server on this machine, app in Waydroid (host = waydroid0 bridge address)
      signal-android-selfhost-waydroid = mkSignalAndroid { staticIpv4 = [ "192.168.240.1" ]; };
      signal-android-install = import ./android/nix/install.nix {
        pkgs = androidPkgs;
        apk = signal-android-selfhost;
        apkUsb = signal-android-selfhost-usb;
        apkWaydroid = signal-android-selfhost-waydroid;
        tlsPort = deployment.tlsPort;
        inherit (signal-android) android-sdk-root;
        buildToolsVersion = signal-android.android.versions.buildTools;
        jdk17 = (import jdk17-old-nixpkgs { inherit system; }).jdk17;
      };

      # Signal Desktop (nixpkgs, from source) for the self-hosted server
      signal-desktop-selfhost = import ./desktop/signal-desktop.nix {
        inherit (pkgs) lib;
        inherit pkgs deployment;
      };
    in
    {
      packages.${system} = {
        inherit
          signal-server
          signal-storage-service
          little-bigtable
          signal-calling-service
          ;
        inherit (stack)
          signal-server-init
          signal-server-stack
          signal-server-smoketest
          signal-server-export-client-config
          ;
        default = stack.signal-server-stack;

        # Unmodified upstream Signal Android v8.9.1 (talks to Signal's production servers)
        signal-android-upstream-apk = signal-android.built-apk;
        signal-android-upstream-aab = signal-android.built-aab;
        signal-android-maven-repo = signal-android.maven-repo;

        inherit signal-desktop-selfhost;

        libsignal-android-jni = libsignal-android.jni;
        libsignal-android-aar = libsignal-android.aar;
        libsignal-client-jar = libsignal-android.clientJar;

        inherit
          signal-android-selfhost
          signal-android-selfhost-usb
          signal-android-selfhost-waydroid
          signal-android-install
          ;
      };

      # NixOS: services.signal-selfhost (runs signal-server-stack as a system service)
      nixosModules.default = import ./nix/module.nix { inherit self; };

      apps.${system} = {
        default = {
          type = "app";
          program = "${stack.signal-server-stack}/bin/signal-server-stack";
        };
        init = {
          type = "app";
          program = "${stack.signal-server-init}/bin/signal-server-init";
        };
        export-client-config = {
          type = "app";
          program = "${stack.signal-server-export-client-config}/bin/signal-server-export-client-config";
        };
        signal-desktop = {
          type = "app";
          program = "${signal-desktop-selfhost}/bin/signal-desktop";
        };
        signal-android-install = {
          type = "app";
          program = "${signal-android-install}/bin/signal-android-install";
        };
        smoketest = {
          type = "app";
          program = "${stack.signal-server-smoketest}/bin/signal-server-smoketest";
        };
      };

      devShells.${system} = {
        default = pkgs.mkShell {
          packages = [
            signal-server
            stack.signal-server-init
            stack.signal-server-stack
            stack.signal-server-smoketest
            signal-storage-service
            little-bigtable
            signal-server.jdk
            pkgs.maven
            pkgs.foundationdb
            pkgs.redis
            pkgs.dynamodb-local
            pkgs.versitygw
            pkgs.curl
            pkgs.jq
          ];
        };
        signal-android = signal-android.devShell;
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
