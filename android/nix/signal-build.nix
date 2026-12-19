{
  system,
  pkgs,
  inputs,
  gradle,
  jdk17,
}:
let
  android = {
    versions = {
      # "cmdline-tools-latest" has no direct equivalent — pin the actual
      # version string available in your nixpkgs' androidenv package set.
      cmdLineToolsVersion = "17.0";
      platformTools = "35.0.2";
      buildTools = "35.0.0";
      ndk = [ "28.0.13004108" ];
    };
    platforms = [ "36" ];
    abis = [
      "armeabi-v7a"
      "arm64-v8a"
    ];
  };

  androidEnv = pkgs.callPackage "${pkgs.path}/pkgs/development/mobile/androidenv" {
    inherit pkgs;
    # Required: androidenv normally prompts interactively to accept SDK
    # licenses. That's not possible inside a sandboxed derivation build,
    # so it MUST be accepted declaratively or `built-apk` will fail.
    licenseAccepted = true;
  };

  androidComposition = androidEnv.composeAndroidPackages {
    cmdLineToolsVersion = android.versions.cmdLineToolsVersion;
    platformToolsVersion = android.versions.platformTools;
    buildToolsVersions = [ android.versions.buildTools ];
    platformVersions = android.platforms;
    abiVersions = android.abis;

    includeSources = false;
    includeSystemImages = false;
    includeEmulator = false;

    includeNDK = true;
    ndkVersions = android.versions.ndk;

    useGoogleAPIs = false;
    includeExtras = [ ];
  };

  android-sdk = androidComposition.androidsdk;
  android-sdk-root = "${android-sdk}/libexec/android-sdk";

  gdn-results = (
    import inputs.maven-fetcher {
      inherit pkgs;
      gradle-verification-metadata-file = ../signal/verification-metadata.xml;
      public-maven-repos = ''
        [
          "https://jitpack.io",
          "https://dl.google.com/dl/android/maven2",
          "https://repo.maven.apache.org/maven2",
          "https://plugins.gradle.org/m2",
          "https://maven.google.com",
          "https://repo1.maven.org/maven2",
          "https://oss.sonatype.org/content/repositories/snapshots",
          "https://dl.cloudsmith.io/qxAgwaeEE1vN8aLU/mobilecoin/mobilecoin/maven",
          "https://raw.githubusercontent.com/signalapp/maven/main/sqlcipher/release",
          "https://raw.githubusercontent.com/signalapp/maven/master/aesgcmprovider/release",
          "https://build-artifacts.signal.org/libraries/maven"
        ]
      '';
    }
  );

  maven-repo = gdn-results.mvn-repo; # artifact copy read `.maven-repo`, which maven-fetcher does not export
  gradleInitScript = gdn-results.gradle-init;


  signal-builder-function = package-type: pkgs.stdenvNoCC.mkDerivation rec {
    pname = "build-signal";
    version = "8.9.1";

    src = pkgs.fetchgit {
      url = "https://github.com/signalapp/Signal-Android.git";
      rev = "refs/tags/v${version}";
      hash = "sha256-ZoAIUK8yRsJp1Fb3GmfuQ2dFzfnd+E1TiKjFZ0PviYY=";

      leaveDotGit = true;
    };

    nativeBuildInputs = [
      android-sdk
      gradle
      jdk17
      pkgs.git
    ];

    ANDROID_HOME = android-sdk-root;
    ANDROID_SDK_ROOT = android-sdk-root;
    ANDROID_NDK_ROOT = "${android-sdk-root}/ndk/${builtins.head android.versions.ndk}";

    commit_hash = builtins.readFile ../signal/commit_hash.txt;

    postPatch = ''
            export GIT_COMMIT_HASH="${builtins.substring 0 12 commit_hash}"
            export GIT_COMMIT_TIMESTAMP="${builtins.readFile ../signal/commit_timestamp.txt}"
            export GIT_TAG="${builtins.readFile ../signal/tag.txt}"

      #       Replace assertions in the Gradle script
            # substituteInPlace "app/build.gradle.kts" \
            #   --replace-fail 'fun getGitHash()' 'fun getGitHash(): String { return System.getenv("GIT_COMMIT_HASH") ?: "unknown"} fun formerGitHash()' \
            #   --replace-fail 'fun getLastCommitTimestamp()' 'fun getLastCommitTimestamp(): String { return System.getenv("GIT_COMMIT_TIMESTAMP") ?: "0" } fun formerLastCommitTimestamp()' \
            #   --replace-fail 'fun getNightlyTagForCurrentCommit()' 'fun getNightlyTagForCurrentCommit(): String { return System.getenv("GIT_TAG") } fun formerCurrentGitTag()'
            #
            echo " -printconfiguration r8-config.txt" >> app/proguard/proguard.cfg

            # AGP records the commit in META-INF/version-control-info.textproto, but only reads
            # .git/HEAD and loose refs; fetchgit leaves HEAD pointing at a packed ref, so detach it
            git rev-parse HEAD > .git/HEAD.detached && mv .git/HEAD.detached .git/HEAD

    '';

    buildPhase = ''
      java --version
      echo "JDK: ${jdk17}"
      echo "Gradle: ${gradle}"
      echo "ANDROID_HOME: $ANDROID_HOME"
      echo "ANDROID_sdk: ${androidComposition.androidsdk}"
      echo "Init script: ${gradleInitScript}"
      gradle ${if package-type=="apk" then "assembleGithubProdRelease" else "bundlePlayProdRelease"} \
        -I ${gradleInitScript} \
        -Dorg.gradle.dependency.verification=lenient \
        -Dorg.gradle.java.home=${jdk17}/lib/openjdk \
        -Dorg.gradle.project.android.aapt2FromMavenOverride=$ANDROID_HOME/build-tools/35.0.0/aapt2
        #--info > gradle_info.txt

    '';

    installPhase = ''
      mkdir -p $out

      cp -R ./app/build/outputs/${if package-type=="apk" then "apk/githubProd/release/Signal-Android-github-prod-universal-release-unsigned-${version}.apk" else "bundle/playProdRelease/Signal-Android-play-prod-release.aab"} $out/

      #cp -R ./app/build $out/
      #cp -R gradle_info.txt $out/
      #cp -R ./lib/libsignal-service/build $out/
      #cp -R ./app/proguard/r8-config.txt $out/
    '';
  };

  devShell = pkgs.mkShell {
    nativeBuildInputs = [
      android-sdk
      pkgs.gradle
      pkgs.jdk17
      pkgs.diffoscope
      #        pkgs.go # was only need to build aesgcmprovider-0.0.4
    ];
  };
  built-apk = signal-builder-function "apk";
  built-aab = signal-builder-function "aab";
in
{
  inherit
    built-apk
    maven-repo
    devShell
    built-aab
    ;
  version = built-apk.version;

  # Building blocks for derived (customised) builds; exporting them does not change any derivation above.
  inherit android-sdk android-sdk-root android gradleInitScript;
  mavenRepositoryToGradleInitScript =
    (import inputs.maven-fetcher {
      inherit pkgs;
      gradle-verification-metadata-file = ../signal/verification-metadata.xml;
    }).mavenRepositoryToGradleInitScriptFunction;
}
