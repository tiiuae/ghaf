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
  suspendGuard = "/run/ghaf-fprint-suspending";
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
    log() {
      ${lib.getExe' pkgs.util-linux "logger"} -t ghaf-fprint-resume -- "$*"
    }

    validState() {
      [[ -r ${resumeState} ]] &&
        read -r phase deadline < ${resumeState} &&
        [[ $deadline =~ ^[0-9]+$ ]] &&
        {
          [[ $phase == sleeping ]] ||
          {
            [[ $phase == resumed ]] &&
            (( BASH_MONOSECONDS < deadline ))
          }
        }
    }

    # Allow the suspend hook time to publish the state.
    for ((i=0; i<10; i++)); do
      if validState; then
        break
      fi

      ${lib.getExe' pkgs.coreutils "sleep"} 0.2
    done

    # Count active polls, not elapsed time, so suspension does not exhaust the budget.
    sleepingPolls=0

    while validState; do
      if [[ $phase == sleeping ]]; then
        ((sleepingPolls += 1))

        if (( sleepingPolls >= 150 )); then
          log "Sleeping state wait timed out"
          exit 1
        fi
      elif [[ $phase == resumed ]]; then
        if ${readerAvailable} >/dev/null 2>&1; then
          log "Reader available: retrying PAM authentication"
          exit 0
        fi
      fi

      ${lib.getExe' pkgs.coreutils "sleep"} 0.2
    done

    log "PAM wait failed: phase=$phase deadline=$deadline now=$BASH_MONOSECONDS"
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

    # Recover if the suspend service fails before normal resume actions run.
    # Otherwise the guard could prevent fingerprint authentication indefinitely.
    systemd.services.systemd-suspend.serviceConfig.ExecStopPost = lib.mkAfter [
      (pkgs.writeShellScript "fprint-suspend-failure-cleanup" ''
        if [[ "$SERVICE_RESULT" != success && -f ${suspendGuard} ]]; then
          ${lib.getExe' pkgs.util-linux "logger"} \
            -t ghaf-fprint-resume \
            "Suspend failed: $SERVICE_RESULT; clearing guard"

          ${lib.getExe' pkgs.coreutils "rm"} -f ${suspendGuard}
          ${publishState "resumed" 5}
          ${lib.getExe' pkgs.systemd "systemctl"} \
            start --no-block fprintd.service
        fi
      '')
    ];

    # Block D-Bus reactivation during suspend: a USB reset in fprintd
    # can prevent the kernel freezer from completing.
    systemd.services.fprintd.unitConfig.ConditionPathExists = "!${suspendGuard}";

    ghaf.services.power-manager.suspend = {
      extraSuspendCommands = ''
        ${lib.getExe' pkgs.coreutils "touch"} ${suspendGuard}
        ${publishState "sleeping" 0}
        ${lib.getExe' pkgs.systemd "systemctl"} stop fprintd.service || true
      '';
      extraResumeCommands = lib.mkBefore ''
        ${lib.getExe' pkgs.coreutils "rm"} -f ${suspendGuard}
        if [[ -f ${resumeState} ]]; then
          ${publishState "resumed" 5}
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
