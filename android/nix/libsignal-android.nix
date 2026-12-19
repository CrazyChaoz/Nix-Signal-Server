# libsignal 0.92.2 with android/libsignal/*.patch applied ("custom environments": runtime-configurable chat
# server host, port, root CA and pinned IPs), packaged as drop-in replacements for the two Maven artifacts
# Signal-Android consumes:
#
#   org.signal:libsignal-android:0.92.2  (AAR: only jni/<abi>/libsignal_jni.so)
#   org.signal:libsignal-client:0.92.2   (JAR: all Java/Kotlin classes, incl. Network and Native)
#
# The native code is rebuilt from source; for the JAR only the two patched classes are recompiled against
# the original artifact (the rest of the JAR is byte-identical to upstream's).
{
  lib,
  pkgs,
  rust-bin,
  libsignal-src,
  android-sdk-root,
  ndkVersion,
  # ABIs to build. Every ABI listed here ends up in the AAR; the others are dropped (their upstream
  # libraries would lack the new JNI entry point).
  abis ? [
    "arm64-v8a"
    "x86_64"
  ],
}:

let
  version = "0.92.2";

  rustTarget =
    abi:
    {
      "arm64-v8a" = "aarch64-linux-android";
      "armeabi-v7a" = "armv7-linux-androideabi";
      "x86_64" = "x86_64-linux-android";
      "x86" = "i686-linux-android";
    }
    .${abi};

  # libsignal pins its toolchain in ./rust-toolchain
  toolchainChannel = lib.removeSuffix "\n" (builtins.readFile "${libsignal-src}/rust-toolchain");
  nightlyDate = lib.removePrefix "nightly-" toolchainChannel;
  rustToolchain = rust-bin.nightly.${nightlyDate}.minimal.override {
    targets = map rustTarget abis;
  };

  src = pkgs.applyPatches {
    name = "libsignal-${version}-selfhost-src";
    src = libsignal-src;
    patches = [ ../libsignal/0001-custom-environment.patch ];
  };

  upstreamJar = pkgs.fetchurl {
    url = "https://build-artifacts.signal.org/libraries/maven/org/signal/libsignal-client/${version}/libsignal-client-${version}.jar";
    # = sha256 in android/signal/verification-metadata.xml
    sha256 = "6fdafc09fecee984412467123157aab7cc6274c400e778de7001437dbde84f4c";
  };
  upstreamAar = pkgs.fetchurl {
    url = "https://build-artifacts.signal.org/libraries/maven/org/signal/libsignal-android/${version}/libsignal-android-${version}.aar";
    sha256 = "d8da8968e62c10cc5f696e7264b2b893d6931a373268ee913a22d753ad4303f2";
  };

  ndk = "${android-sdk-root}/ndk/${ndkVersion}";

  # --- native code ---------------------------------------------------------------------------------------
  jni = pkgs.stdenv.mkDerivation {
    pname = "libsignal-jni-android";
    inherit version src;

    cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
      inherit src;
      name = "libsignal-${version}-vendor";
      hash = "sha256-HBrg//iKNo5/TuVtf9NuVbAyrhul2VVXwC0an7jGEgs=";
    };

    nativeBuildInputs = [
      rustToolchain
      pkgs.rustPlatform.cargoSetupHook
      pkgs.cmake
      pkgs.perl
      pkgs.protobuf
      pkgs.python3
      pkgs.git
    ];

    # boring-sys runs cmake itself; don't let the setup hook configure the workspace
    dontUseCmakeConfigure = true;

    env = {
      ANDROID_NDK_HOME = ndk;
      ANDROID_NDK_ROOT = ndk;
      LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";
      PROTOC = "${pkgs.protobuf}/bin/protoc";
      # nix' cc wrapper must not inject host flags into NDK compilations
      NIX_HARDENING_ENABLE = "";
    };

    # Mirrors the Android section of upstream's java/build_jni.sh
    buildPhase = ''
      runHook preBuild

      export CARGO_PROFILE_RELEASE_OPT_LEVEL=s
      export CFLAGS="-DOPENSSL_SMALL -flto=full ''${CFLAGS:-}"
      export CXXFLAGS="-DOPENSSL_SMALL -flto=full ''${CXXFLAGS:-}"
      export CARGO_PROFILE_RELEASE_LTO=fat
      export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
      export BORING_BSSL_RUST_CPPLIB="static:-bundle=c++"

      TC=$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin)
      API=23
      export CC_aarch64_linux_android="$TC/aarch64-linux-android$API-clang"
      export CC_armv7_linux_androideabi="$TC/armv7a-linux-androideabi$API-clang"
      export CC_x86_64_linux_android="$TC/x86_64-linux-android$API-clang"
      export CC_i686_linux_android="$TC/i686-linux-android$API-clang"
      export CXX_aarch64_linux_android="$CC_aarch64_linux_android++"
      export CXX_armv7_linux_androideabi="$CC_armv7_linux_androideabi++"
      export CXX_x86_64_linux_android="$CC_x86_64_linux_android++"
      export CXX_i686_linux_android="$CC_i686_linux_android++"
      export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CC_aarch64_linux_android"
      export CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_LINKER="$CC_armv7_linux_androideabi"
      export CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER="$CC_x86_64_linux_android"
      export CARGO_TARGET_I686_LINUX_ANDROID_LINKER="$CC_i686_linux_android"
      export TARGET_AR="$TC/llvm-ar"
      export RUSTFLAGS="--cfg curve25519_dalek_bits=\"64\" ''${RUSTFLAGS:-}"

      for abi in ${lib.escapeShellArgs abis}; do
        case "$abi" in
          arm64-v8a) target=aarch64-linux-android ;;
          armeabi-v7a) target=armv7-linux-androideabi ;;
          x86_64) target=x86_64-linux-android ;;
          x86) target=i686-linux-android ;;
        esac
        echo "=== building libsignal_jni for $abi ($target)"
        cargo build --offline --release -p libsignal-jni --target "$target"
        install -Dm644 "target/$target/release/libsignal_jni.so" "jni-out/$abi/libsignal_jni.so"
      done

      runHook postBuild
    '';

    installPhase = ''
      mkdir -p $out
      cp -r jni-out/. $out/
    '';

    dontStrip = true; # stripped by the Android app build (AGP), like upstream's AAR
    dontPatchELF = true;
    dontFixup = true;
  };

  # --- Java/Kotlin -----------------------------------------------------------------------------------------
  clientJar = pkgs.stdenvNoCC.mkDerivation {
    pname = "libsignal-client-selfhost";
    inherit version src;

    nativeBuildInputs = [
      pkgs.kotlin
      pkgs.jdk17
      pkgs.zip
      pkgs.unzip
    ];

    buildPhase = ''
      mkdir -p out/kt out/java
      # Native is an internal Kotlin object: compile as a friend of the original module
      kotlinc -nowarn -module-name libsignal-client -Xfriend-paths=${upstreamJar} \
        -jvm-target 17 -language-version 2.2 -api-version 2.2 \
        -cp ${upstreamJar} -d out/kt java/shared/java/org/signal/libsignal/internal/Native.kt
      javac --release 17 -nowarn -cp "out/kt:${upstreamJar}" -d out/java \
        java/client/src/main/java/org/signal/libsignal/net/Network.java

      cp ${upstreamJar} libsignal-client-${version}.jar
      chmod u+w libsignal-client-${version}.jar
      # desktop natives are irrelevant on Android and would be stale (no custom-environment entry point)
      zip -q -d libsignal-client-${version}.jar 'libsignal_jni*.so' || true
      (cd out/kt && zip -q -r -X ../../libsignal-client-${version}.jar org)
      (cd out/java && zip -q -r -X ../../libsignal-client-${version}.jar org)
      unzip -l libsignal-client-${version}.jar | grep -q 'net/Network$CustomEnvironment.class'
    '';

    installPhase = ''
      install -Dm644 libsignal-client-${version}.jar $out/libsignal-client-${version}.jar
    '';
  };

  aar = pkgs.runCommand "libsignal-android-selfhost-${version}" { nativeBuildInputs = [ pkgs.zip pkgs.unzip ]; } ''
    mkdir aar && cd aar
    unzip -q ${upstreamAar}
    chmod -R u+w .
    # replace native code; drop testing libraries and ABIs we did not rebuild
    rm -rf jni
    mkdir jni
    cp -r ${jni}/. jni/
    rm -f ../libsignal-android-${version}.aar
    zip -q -r -X ../libsignal-android-${version}.aar .
    install -Dm644 ../libsignal-android-${version}.aar $out/libsignal-android-${version}.aar
  '';
in
{
  inherit
    jni
    clientJar
    aar
    src
    rustToolchain
    version
    abis
    ;
}
