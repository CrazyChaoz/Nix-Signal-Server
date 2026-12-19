{
  lib,
  maven,
  makeWrapper,
  stdenv,
  zlib,
  signal-server,
  src,
  version,
}:

let
  # Same JDK and the same NixOS-patched protoc 4.36.2 as the chat server build
  inherit (signal-server.passthru) jdk protoc;
in
maven.buildMavenPackage {
  pname = "signal-storage-service";
  inherit version src;

  mvnJdk = jdk;
  mvnHash = "sha256-zbes9xdUZeqwloY5X/q3ZzVL0xGdxV5t832VJdNiRiM=";

  doCheck = false;

  mvnParameters = lib.concatStringsSep " " [
    "-Dproject.build.outputTimestamp=1980-01-01T00:00:02Z"
    "dependency:copy-dependencies"
    "-DincludeScope=runtime"
  ];

  nativeBuildInputs = [ makeWrapper ];

  postPatch = ''
    # jgitver needs git metadata, which the Nix sandbox does not have
    rm .mvn/extensions.xml
    substituteInPlace pom.xml --replace-fail '<version>JGITVER</version>' '<version>${version}</version>'

    substituteInPlace pom.xml \
      --replace-fail \
        '<protocArtifact>com.google.protobuf:protoc:''${protobuf.version}:exe:''${os.detected.classifier}</protocArtifact>' \
        '<protocExecutable>${protoc}/bin/protoc</protocExecutable>'

    # Self-hosting add-on: `bigtable.type: selfhost` (see nix/storage-overlay-src)
    cp -r ${./storage-overlay-src}/. .
    chmod -R u+w .
    mkdir -p src/main/resources/META-INF/services
    echo org.signal.storageservice.configuration.SelfHostedBigTableConfiguration \
      >> src/main/resources/META-INF/services/org.signal.storageservice.configuration.BigTableConfiguration
  '';

  installPhase = ''
    runHook preInstall

    share=$out/share/signal-storage-service
    mkdir -p $share/lib $out/bin
    cp target/dependency/*.jar $share/lib/
    cp target/StorageService-*.jar $share/lib/
    rm -f $share/lib/*-tests.jar $share/lib/*-sources.jar

    # upstream test config, the base that signal-server-init renders the storage config from
    cp -r src/test/resources/config $share/upstream-test-config

    makeWrapper ${jdk}/bin/java $out/bin/signal-storage-service \
      --prefix LD_LIBRARY_PATH : ${
        lib.makeLibraryPath [
          stdenv.cc.cc.lib
          zlib
        ]
      } \
      --add-flags "\''${SIGNAL_STORAGE_JAVA_OPTS:-}" \
      --add-flags "--enable-native-access=ALL-UNNAMED" \
      --add-flags "-cp '$share/lib/*'" \
      --add-flags "org.signal.storageservice.StorageService"

    runHook postInstall
  '';

  meta = {
    description = "Signal storage service (groups v2 + storage sync), for self-hosting";
    homepage = "https://github.com/signalapp/storage-service";
    license = lib.licenses.agpl3Only;
    platforms = [ "x86_64-linux" ];
    mainProgram = "signal-storage-service";
  };
}
