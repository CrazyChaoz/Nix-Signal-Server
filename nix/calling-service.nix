# Signal-Calling-Service (group calls / call links): the SFU ("calling backend"), its signaling front
# ("calling frontend") and the DynamoDB table bootstrap from upstream's docker-compose setup.
{
  lib,
  rustPlatform,
  protobuf,
  cmake,
  perl,
  src,
  version,
}:

rustPlatform.buildRustPackage {
  pname = "signal-calling-service";
  inherit version src;

  patches = [
    # bootstrap: DynamoDB endpoint/region from the environment, idempotent table creation
    ./calling/0001-bootstrap-selfhost.patch
    # frontend: backend signaling port configurable (upstream hardcodes 8080 = our chat server)
    ./calling/0002-frontend-backend-port.patch
    # generate_calling_params: V1 ("standard") call link params; Signal-Server's Java API only makes V0
    ./calling/0003-generate-calling-params.patch
  ];

  cargoHash = "sha256-0YkMpwNwp1mj5JKNqHxfF8iNkUDlDDRVUIwmHmbLd3k=";

  nativeBuildInputs = [
    protobuf
    cmake # aws-lc-sys
    perl
  ];

  env.PROTOC = "${protobuf}/bin/protoc";

  # nixpkgs' cargo setup forces -sys crates onto system libraries (AWS_LC_SYS_USE_SYSTEM=1, ...);
  # aws-lc-sys (AWS SDK -> frontend's DynamoDB client) has to build its vendored, lock-pinned AWS-LC
  dontCargoUseSystemLibs = true;

  cargoBuildFlags = [
    "-p"
    "calling_backend"
    "-p"
    "calling_frontend"
    "-p"
    "bootstrap"
  ];

  # the test suites expect docker-compose / network services
  doCheck = false;

  postInstall = ''
    mv $out/bin/bootstrap $out/bin/calling_bootstrap_dynamodb
  '';

  meta = {
    description = "Signal's group calling server (SFU + frontend)";
    homepage = "https://github.com/signalapp/Signal-Calling-Service";
    license = lib.licenses.agpl3Only;
    mainProgram = "calling_frontend";
  };
}
