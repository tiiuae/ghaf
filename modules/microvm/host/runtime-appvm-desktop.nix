# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.virtualization.microvm.runtimeAppvm;
  catalogDir = "/persist/ghaf-runtime-catalog";
in
{
  config = lib.mkIf cfg.enable {
    environment.etc."ghaf/runtime-appvm/catalog.json".source =
      ./runtime-appvm-catalog-${pkgs.stdenv.hostPlatform.system}.json;
    ghaf.virtualization.vmConfig.sysvms.guivm.extraModules = [
      (
        { pkgs, ... }:
        {
          environment.systemPackages = [ pkgs.ghaf-runtime-store ];
          systemd.user = {
            timers.ghaf-runtime-launchers = {
              wantedBy = [ "graphical-session.target" ];
              partOf = [ "graphical-session.target" ];
              timerConfig = {
                OnActiveSec = "1s";
                OnUnitInactiveSec = "5min";
                AccuracySec = "1s";
              };
            };
            services.ghaf-runtime-launchers = {
              description = "Synchronize installed AppVM desktop launchers";
              partOf = [ "graphical-session.target" ];
              serviceConfig = {
                Type = "oneshot";
                ExecStart = "${lib.getExe pkgs.ghaf-runtime-store} sync";
              };
            };
          };
        }
      )
    ];

    systemd = {
      sockets.ghaf-runtime-appvm = {
        wantedBy = [ "sockets.target" ];
        socketConfig = {
          ListenStream = "vsock::13651";
          Accept = true;
          MaxConnections = 12;
        };
      };
      services."ghaf-runtime-appvm@" = {
        description = "Handle a desktop AppVM request";
        after = [ "ghaf-runtime-recover.service" ];
        path = [ pkgs.ghaf-runtime-appvm ];
        unitConfig.RequiresMountsFor = "/persist";
        serviceConfig = {
          StandardInput = "socket";
          StandardError = "journal";
          ExecStart = "${lib.getExe pkgs.ghaf-runtime-transport} ${toString config.ghaf.networking.hosts.gui-vm.cid}";
        };
      };
      services.ghaf-runtime-recover = {
        description = "Resume interrupted AppVM removal";
        wants = [ "ghaf-device-manager.service" ];
        after = [ "ghaf-device-manager.service" ];
        wantedBy = [ "multi-user.target" ];
        unitConfig.RequiresMountsFor = "/persist";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe pkgs.ghaf-runtime-appvm} recover";
          Restart = "on-failure";
          RestartSec = 10;
        };
      };
      timers.ghaf-runtime-catalog = lib.mkIf (cfg.catalogUrl != null) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "1h";
        };
      };
      tmpfiles.rules = [
        "d ${catalogDir} 0750 ghaf-runtime-catalog ghaf-runtime-catalog -"
        # Adopt the previous StateDirectory once on hosts with a persistent root.
        "C ${catalogDir}/catalog.json 0644 root root - /var/lib/private/ghaf-runtime-appvm/catalog.json"
      ];
      services.ghaf-runtime-catalog = lib.mkIf (cfg.catalogUrl != null) {
        description = "Refresh the trusted AppVM catalog";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        unitConfig.RequiresMountsFor = catalogDir;
        serviceConfig = {
          Type = "oneshot";
          User = "ghaf-runtime-catalog";
          DynamicUser = true;
          ReadWritePaths = [ catalogDir ];
          UMask = "0022";
        };
        path = [
          pkgs.curl
          pkgs.jq
        ];
        script = ''
          tmp=$(mktemp "${catalogDir}/.catalog-XXXXXX")
          trap 'rm -f "$tmp"' EXIT
          curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --max-time 120 --max-filesize 4194304 -o "$tmp" ${lib.escapeShellArg cfg.catalogUrl}
          jq -e '(.schemaVersion == 1) and (.apps | type == "array") and
            all(.apps[];
              ([.id,.name,.description,.version,.system,.entryPoint,.outPath] | all(type == "string")) and
              (.id | test("^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$")))
            and ([.apps[].id] | length == (unique | length))' "$tmp" > /dev/null
          chmod 644 "$tmp"
          mv -T "$tmp" "${catalogDir}/catalog.json"
        '';
      };
    };
    users = {
      users.ghaf-runtime-catalog = {
        isSystemUser = true;
        group = "ghaf-runtime-catalog";
      };
      groups.ghaf-runtime-catalog = { };
    };
  };
}
