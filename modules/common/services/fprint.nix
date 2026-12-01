# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkEnableOption mkIf;
  cfg = config.ghaf.services.fprint;
  resumeState = "/run/ghaf-fprint-resume";
  publishState = phase: seconds: ''
    echo "${phase} $((BASH_MONOSECONDS + ${toString seconds}))" |
      ${lib.getExe' pkgs.coreutils "install"} -m 0644 /dev/stdin ${resumeState}.new &&
      ${lib.getExe' pkgs.coreutils "mv"} -f ${resumeState}.new ${resumeState}
  '';
  readerAvailable = lib.concatStringsSep " " [
    "${lib.getExe' pkgs.coreutils "timeout"} 1s"
    "${lib.getExe' pkgs.systemd "busctl"} call net.reactivated.Fprint"
    "/net/reactivated/Fprint/Manager net.reactivated.Fprint.Manager GetDefaultDevice"
  ];
  waitForReader = pkgs.writeShellScript "wait-for-resumed-fingerprint-reader" ''
    while [[ -r ${resumeState} ]] && read -r phase deadline < ${resumeState} && (( BASH_MONOSECONDS < deadline )); do
      if [[ $phase == resumed ]] && ${readerAvailable} >/dev/null 2>&1; then
        exit 0
      fi
      ${lib.getExe' pkgs.coreutils "sleep"} 0.2
    done
    exit 1
  '';
in
{
  _file = ./fprint.nix;

  options.ghaf.services.fprint = {
    enable = mkEnableOption "fingerprint reader support";
  };

  config = mkIf cfg.enable {
    # Enable service and package for fingerprint reader
    services.fprintd.enable = true;
    environment.systemPackages = [
      pkgs.fprintd
      pkgs.fingwit
    ];

    ghaf.services.power-manager.suspend = {
      extraSuspendCommands = ''
        if ${readerAvailable} >/dev/null 2>&1; then
          ${publishState "sleeping" 30}
        else
          ${lib.getExe' pkgs.coreutils "rm"} -f ${resumeState}
        fi
        ${lib.getExe' pkgs.systemd "systemctl"} stop fprintd.service || true
      '';
      extraResumeCommands = lib.mkBefore ''
        if [[ -f ${resumeState} ]]; then
          ${publishState "resumed" 10}
          ${lib.getExe' pkgs.systemd "systemctl"} start --no-block fprintd.service
        fi
      '';
    };

    security.pam.services.cosmic-greeter.rules.auth =
      let
        fingerprint = config.security.pam.services.cosmic-greeter.rules.auth.fprintd;
      in
      mkIf (config.ghaf.graphics.login-manager.enable or false) {
        # A reader lost during verification can return in the same PAM transaction.
        fprintd.control = lib.mkForce "[success=done new_authtok_reqd=done authinfo_unavail=ignore default=2]";
        fprint_resume_wait = {
          inherit (fingerprint) enable;
          order = fingerprint.order + 1;
          control = "[success=ignore default=1]";
          modulePath = "${pkgs.linux-pam}/lib/security/pam_exec.so";
          args = [
            "quiet"
            "quiet_log"
            "type=auth"
            "${waitForReader}"
          ];
        };
        fprint_resume_retry = {
          inherit (fingerprint) enable modulePath args;
          order = fingerprint.order + 2;
          control = "sufficient";
        };
      };

    ghaf = {
      systemd.withPolkit = true;
      security.audit.extraRules = [
        "-w /var/lib/fprint/ -p wa -k fprint"
      ];
      # Persistent storage
      storagevm.directories = lib.mkIf config.ghaf.storagevm.enable [
        {
          directory = "/var/lib/fprint";
          user = "root";
          group = "root";
          mode = "0700";
        }
      ];
    };

    # Enable polkit and add rules
    security = {
      polkit = {
        enable = true;
        # Polkit rules for fingerprint reader
        extraConfig = ''
          // Allow user to verify fingerprints
          polkit.addRule(function(action, subject) {
          if (action.id == "net.reactivated.fprint.device.verify" &&
              subject.isInGroup ("users")) {
            return polkit.Result.YES;
            }
          });
          // Allow user to enroll fingerprints
          polkit.addRule(function(action, subject) {
          if (action.id == "net.reactivated.fprint.device.enroll" &&
              subject.isInGroup ("users")) {
            return polkit.Result.YES;
            }
          });
        '';
      };
    };
  };
}
