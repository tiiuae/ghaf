# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  pkgs,
  lib,
  cfg,
}:
let
  inherit (lib) getExe strings;
  basePort = 1100;
  # CID values - use option values if set, otherwise look up from hosts
  cid = cfg.vmCid;
  guivmCID = cfg.guivmCid;

  waypipePort = basePort + cid;
  waypipeBaseCmd =
    let
      socket =
        if cfg.serverSocketPath != null then
          "-s ${cfg.serverSocketPath}"
        else
          "--vsock -s ${toString waypipePort}";
    in
    "${getExe pkgs.waypipe} --compress none --no-gpu ${socket}";
  waypipeBorder = strings.optionalString (
    cfg.waypipeBorder && cfg.vm.borderColor != null
  ) "--border \"${cfg.vm.borderColor}\"";

in
{
  inherit basePort waypipePort waypipeBaseCmd;
  waypipeClientService = {
    enable = true;
    description = "Waypipe Client Service For ${cfg.vm.name}";
    serviceConfig = {
      Type = "simple";
      Restart = "always";
      RestartSec = "1";
      ExecStart =
        let
          titlePrefix = ''--title-prefix "${cfg.vm.name} · "'';
          secctx = "--secctx \"${cfg.vm.name}\"";
        in
        ''
          ${waypipeBaseCmd} ${titlePrefix} ${secctx} ${waypipeBorder} client
        '';
    };
    startLimitIntervalSec = 0;
    partOf = [ "ghaf-session.target" ];
    wantedBy = [ "ghaf-session.target" ];
  };

  proxy = port: {
    enable = true;
    description = "vsockproxy for ${cfg.vm.name}";
    serviceConfig = {
      Type = "simple";
      Restart = "always";
      RestartSec = "1";
      ExecStart = "${getExe pkgs.vsockproxy} ${toString port} ${toString guivmCID} ${toString port} ${toString cid}";
    };
    startLimitIntervalSec = 0;
    wantedBy = [ "multi-user.target" ];
  };
}
