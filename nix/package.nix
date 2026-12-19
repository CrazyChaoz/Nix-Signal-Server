{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  maven,
  makeWrapper,
  temurin-bin-27,
  foundationdb,
  zlib,
  xz,
  src,
  version,
}:

let
  jdk = temurin-bin-27;

  # Upstream's build downloads prebuilt protoc / grpc-java plugin binaries from Maven Central. Those are generic
  # glibc binaries that do not run on NixOS, so we fetch the exact same versions and patch them.
  # Keep these versions in sync with `protobuf.version` / `grpc.version` in upstream's root pom.xml.
  mavenExe =
    {
      name,
      url,
      hash,
    }:
    stdenv.mkDerivation {
      inherit name;
      src = fetchurl { inherit url hash; };
      dontUnpack = true;
      nativeBuildInputs = [ autoPatchelfHook ];
      buildInputs = [ stdenv.cc.cc.lib ];
      installPhase = ''
        install -Dm755 $src $out/bin/${name}
      '';
    };

  protoc = mavenExe {
    name = "protoc";
    url = "https://repo1.maven.org/maven2/com/google/protobuf/protoc/4.36.2/protoc-4.36.2-linux-x86_64.exe";
    hash = "sha256-9u4i1lNhM4RZII2ov/gBycpol0HLqRh7NJkN1FGY+GQ=";
  };

  protoc-gen-grpc-java = mavenExe {
    name = "protoc-gen-grpc-java";
    url = "https://repo1.maven.org/maven2/io/grpc/protoc-gen-grpc-java/1.76.3/protoc-gen-grpc-java-1.76.3-linux-x86_64.exe";
    hash = "sha256-o5PThkusKHC2t3XTYAxzRPt4OKKkWY7mql9FqqSC8dM=";
  };

  # FoundationDB client library: the official release build, as in Signal's own packaging. The JNI
  # library inside the fdb-java jar is built with clang/libc++ and exports its C++ runtime; with a
  # gcc-built libfdb_c (nixpkgs) the first exception libfdb_c throws internally (on any transient
  # database error) unwinds through the wrong runtime and aborts the JVM. Same minor version as the
  # fdbserver in the stack (nixpkgs' foundationdb).
  libfdb_c = stdenv.mkDerivation {
    pname = "libfdb_c";
    inherit (foundationdb) version;
    src = fetchurl {
      url = "https://github.com/apple/foundationdb/releases/download/${foundationdb.version}/libfdb_c.x86_64.so";
      hash = "sha256-jJah96tWHNOOFuTCacXlCuD9gGOFTg1yyJM5p6wbaHM=";
    };
    dontUnpack = true;
    nativeBuildInputs = [ autoPatchelfHook ];
    buildInputs = [
      stdenv.cc.cc.lib
      zlib
      xz
    ];
    installPhase = ''
      install -Dm755 $src $out/lib/libfdb_c.so
    '';
  };

  # Native libraries that JNI code (FoundationDB, libsignal, luajava, netty, ...) loads at runtime
  runtimeLibraryPath = lib.makeLibraryPath [
    libfdb_c
    stdenv.cc.cc.lib
    zlib
  ];
in
maven.buildMavenPackage {
  pname = "signal-server";
  inherit version src;

  mvnJdk = jdk;
  mvnHash = "sha256-uCrHoEXIkSSseRrQa7CxHiSod9196jwPYff7hRP6KUg=";

  # Compile tests (they contain the stub/local implementations we rely on), but do not run them:
  # they need Docker/Testcontainers.
  doCheck = false;

  # - only build the server module (and the modules it depends on)
  # - never pull in the private spam-filter module / production packaging (shade, jib, libfdb_c download)
  # - copy the full test-scope classpath next to the jars so we can run without Maven
  mvnParameters = lib.concatStringsSep " " [
    "-pl service -am"
    "-P '!exclude-spam-filter,!include-spam-filter'"
    "-Dproject.build.outputTimestamp=1980-01-01T00:00:02Z"
    "dependency:copy-dependencies"
    "-DincludeScope=test"
    "-Dmdep.useRepositoryLayout=false"
  ];

  nativeBuildInputs = [ makeWrapper ];

  postPatch = ''
    # jgitver derives the version from git metadata, which we do not have in the Nix sandbox
    rm .mvn/extensions.xml
    for pom in pom.xml */pom.xml; do
      substituteInPlace "$pom" --replace-quiet '<version>JGITVER</version>' '<version>${version}</version>'
    done

    # Use NixOS-compatible protoc binaries instead of downloading them during the build
    substituteInPlace pom.xml \
      --replace-fail \
        '<protocArtifact>com.google.protobuf:protoc:''${protobuf.version}:exe:''${os.detected.classifier}</protocArtifact>' \
        '<protocExecutable>${protoc}/bin/protoc</protocExecutable>' \
      --replace-fail \
        '<pluginArtifact>io.grpc:protoc-gen-grpc-java:''${grpc.version}:exe:''${os.detected.classifier}</pluginArtifact>' \
        '<pluginExecutable>${protoc-gen-grpc-java}/bin/protoc-gen-grpc-java</pluginExecutable>'

    # Self-hosting: S3-compatible servers (versitygw, garage, ...) running on localhost need path-style
    # addressing, upstream only ever talks to AWS so it uses virtual-host style.
    substituteInPlace service/src/main/java/org/whispersystems/textsecuregcm/WhisperServerService.java \
      --replace-fail \
        '.endpointOverride(config.getPagedSingleUseKEMPreKeyStore().endpointOverride())' \
        '.endpointOverride(config.getPagedSingleUseKEMPreKeyStore().endpointOverride()).forcePathStyle(config.getPagedSingleUseKEMPreKeyStore().endpointOverride() != null)' \
      --replace-fail \
        '.endpointOverride(config.getCdnConfiguration().endpointOverride())' \
        '.endpointOverride(config.getCdnConfiguration().endpointOverride()).forcePathStyle(config.getCdnConfiguration().endpointOverride() != null)'

    # Self-hosting add-ons (see nix/overlay-src)
    cp -r ${./overlay-src}/. .
    chmod -R u+w .
    echo org.whispersystems.textsecuregcm.configuration.SelfHostedDynamoDbFactory \
      >> service/src/test/resources/META-INF/services/org.whispersystems.textsecuregcm.configuration.DynamoDbClientFactory
  '';

  installPhase = ''
    runHook preInstall

    share=$out/share/signal-server
    mkdir -p $share/lib $out/bin

    cp service/target/dependency/*.jar $share/lib/
    # main jar + test jar (the test jar holds the stub implementations and our self-hosting add-ons)
    cp service/target/*.jar $share/lib/

    # Upstream test config + test secrets: the base that signal-server-init builds on
    cp -r service/src/test/resources/config $share/upstream-test-config

    mkJavaWrapper() {
      makeWrapper ${jdk}/bin/java "$out/bin/$1" \
        --prefix LD_LIBRARY_PATH : ${runtimeLibraryPath} \
        --add-flags "\''${SIGNAL_SERVER_JAVA_OPTS:-}" \
        --add-flags "--enable-native-access=ALL-UNNAMED" \
        --add-flags "-cp '$share/lib/*'\"\''${SIGNAL_SERVER_EXTRA_CLASSPATH:+:\$SIGNAL_SERVER_EXTRA_CLASSPATH}\"" \
        --add-flags "$2"
    }

    # `signal-server server <config.yml>` (and all other upstream Dropwizard commands)
    mkJavaWrapper signal-server org.whispersystems.textsecuregcm.WhisperServerService
    # Plain `java` with the server classpath and native libraries (e.g. `signal-server-java Foo.java`)
    mkJavaWrapper signal-server-java ""
    # Prints freshly generated server identities as KEY=VALUE lines
    mkJavaWrapper signal-server-keygen org.whispersystems.textsecuregcm.selfhost.SelfHostedKeygen

    runHook postInstall
  '';

  passthru = {
    inherit jdk protoc protoc-gen-grpc-java;
  };

  meta = {
    description = "Signal-Server, built with its test-scope stubs for self-hosted experimentation";
    homepage = "https://github.com/signalapp/Signal-Server";
    license = lib.licenses.agpl3Only;
    platforms = [ "x86_64-linux" ];
    mainProgram = "signal-server";
  };
}
