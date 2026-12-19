# NixOS module: runs signal-server-stack (Signal-Server, storage-service, calling service, TURN and
# their backends) as one system service.
#
#   imports = [ signal-selfhost.nixosModules.default ];
#   services.signal-selfhost = {
#     enable = true;
#     domain = "signal.example.org";
#     publicIpv4 = [ "203.0.113.10" ];
#     openFirewall = true;
#   };
#
# Clients are built from the description the service writes on every start:
# /var/lib/signal-selfhost/deployment.json -> deployment/deployment.json in your copy of this repo.
{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.signal-selfhost;
  inherit (lib) mkOption types;
in
{
  options.services.signal-selfhost = {
    enable = lib.mkEnableOption "a self-hosted Signal server (Signal-Server + storage-service + calling)";

    package = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.signal-server-stack;
      defaultText = lib.literalExpression "signal-selfhost.packages.\${system}.signal-server-stack";
      description = "The signal-server-stack package.";
    };

    domain = mkOption {
      type = types.str;
      default = "signal.test";
      example = "signal.example.org";
      description = ''
        Clients use chat., storage., cdn. and sfu.<domain>. The names don't need DNS records as long
        as the clients pin {option}`clientStaticIpv4` (the default): any name works, also one you
        don't own. Changing it requires rebuilding all clients.
      '';
    };

    tlsPort = mkOption {
      type = types.port;
      default = 443;
      description = "Port of the TLS front door (all four host names, by SNI).";
    };

    listenAddress = mkOption {
      type = types.str;
      default = "0.0.0.0";
      description = "Address the public services (TLS front door, TURN, call media) listen on.";
    };

    publicIpv4 = mkOption {
      type = types.listOf types.str;
      example = [ "203.0.113.10" ];
      description = ''
        IPv4 address(es) clients reach this server at, e.g. the public address of a host behind NAT
        (forward the ports listed in {option}`openFirewall`). Handed out for TURN and group call media.
      '';
    };

    clientStaticIpv4 = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      description = ''
        Addresses written to deployment.json, i.e. pinned in clients instead of DNS. `null`: same as
        {option}`publicIpv4`. `[ ]`: clients resolve the host names via DNS (then they need records).
      '';
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open the TLS port (TCP), TURN (3478 TCP+UDP) and group call media (10000 TCP+UDP). Nothing
        else has to be reachable; the calling backend's signaling port must not be.
      '';
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        SIGNAL_SERVER_JAVA_OPTS = "-Xmx2g";
      };
      description = "Further SIGNAL_* variables for signal-server-stack (see README).";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.signal-selfhost = {
      isSystemUser = true;
      group = "signal-selfhost";
      home = "/var/lib/signal-selfhost";
    };
    users.groups.signal-selfhost = { };

    systemd.services.signal-selfhost = {
      description = "Self-hosted Signal server stack";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        SIGNAL_STATE_DIR = "/var/lib/signal-selfhost";
        HOME = "/var/lib/signal-selfhost";
        SIGNAL_DOMAIN = cfg.domain;
        SIGNAL_TLS_PORT = toString cfg.tlsPort;
        SIGNAL_TLS_BIND = cfg.listenAddress;
        SIGNAL_PUBLIC_IPV4 = lib.concatStringsSep " " cfg.publicIpv4;
      }
      // lib.optionalAttrs (cfg.clientStaticIpv4 != null) {
        SIGNAL_CLIENT_STATIC_IPV4 = lib.concatStringsSep " " cfg.clientStaticIpv4;
      }
      // cfg.environment;
      serviceConfig = {
        ExecStart = lib.getExe' cfg.package "signal-server-stack";
        User = "signal-selfhost";
        Group = "signal-selfhost";
        StateDirectory = "signal-selfhost";
        StateDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = "10s";
        LimitNOFILE = 65536;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
      }
      // lib.optionalAttrs (cfg.tlsPort < 1024) {
        AmbientCapabilities = "CAP_NET_BIND_SERVICE";
      };
    };

    networking.firewall = lib.mkIf cfg.openFirewall {
      allowedTCPPorts = [
        cfg.tlsPort
        3478
        10000
      ];
      allowedUDPPorts = [
        3478
        10000
      ];
    };
  };
}
