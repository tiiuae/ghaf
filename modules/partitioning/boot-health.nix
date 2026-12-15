# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ghaf.boot-health;
  bootCheck = name: config.microvm.vms.${name}.evaluatedConfig.external.bootCheck or null;
  vmNames =
    cfg.requiredVmNames ++ lib.optional (cfg.debugUnhealthyMicrovm != null) cfg.debugUnhealthyMicrovm;
  vmServices = map (name: "microvm@${name}.service") vmNames;
  health = pkgs.writeShellApplication {
    name = "ghaf-boot-health";
    runtimeInputs = with pkgs; [
      coreutils
      cryptsetup
      util-linux
      systemd
    ];
    text = ''
      bootctl=${pkgs.systemd}/bin/bootctl
      bless_boot=${pkgs.systemd}/lib/systemd/systemd-bless-boot
      boot_status="$($bless_boot status 2>/dev/null || true)"
      current_stub=""
      while IFS= read -r status_line; do
        if [[ "$status_line" == *"/EFI/Linux/"* ]]; then
          current_stub="''${status_line##*/EFI/Linux/}"
          break
        fi
      done < <("$bootctl" status --no-pager 2>/dev/null || true)

      trial_boot=false
      trial_entry=""
      trial_tries_left=""
      # Once the final try has been consumed, systemd-bless-boot no longer
      # reports "indeterminate", but the currently executing UKI still has
      # its boot-counting suffix (for example +0-3.efi).  It remains a failed
      # trial and must reboot so systemd-boot can select the blessed fallback.
      if [[ "$current_stub" =~ ^(.+)\+([0-9]+)(-[0-9]+)?\.efi$ ]]; then
        trial_boot=true
        trial_entry="''${BASH_REMATCH[1]}.efi"
        trial_tries_left="''${BASH_REMATCH[2]}"
      elif [[ "$boot_status" == "indeterminate" ]]; then
        # Fail closed if systemd reports a trial but bootctl does not expose a
        # parseable counter. Rebooting here could consume the fallback early.
        trial_boot=true
      fi

      fail() {
        echo "ghaf-boot-health: $*" >&2
        if $trial_boot; then
          if [[ -z "$trial_entry" || -z "$trial_tries_left" ]]; then
            echo "ghaf-boot-health: cannot safely identify the current trial entry" >&2
            exit 1
          fi
          # LoaderEntryOneShot is consumed when an attempt starts. Re-arm the
          # same entry while tries remain; after +0, leave the persistent
          # blessed default untouched so the reboot selects the fallback.
          if (( trial_tries_left > 0 )); then
            "$bootctl" set-oneshot "$trial_entry" || {
              echo "ghaf-boot-health: could not schedule the next trial attempt" >&2
              exit 1
            }
          fi
          systemctl reboot --message="Ghaf A/B trial health check failed: $*"
        fi
        exit 1
      }

      findmnt --mountpoint /boot --types vfat --options rw >/dev/null \
        || fail "/boot is not a mounted writable ESP"
      cryptsetup status ${lib.escapeShellArg cfg.luksMapper} >/dev/null \
        || fail "LUKS mapping ${cfg.luksMapper} is not active"
      veritysetup status ${lib.escapeShellArg cfg.verityMapper} >/dev/null \
        || fail "verity mapping ${cfg.verityMapper} is not active"
      findmnt --mountpoint /nix/store >/dev/null || fail "/nix/store is not mounted"
      findmnt --mountpoint /persist >/dev/null || fail "/persist is not mounted"
      ${lib.concatMapStringsSep "\n" (service: ''
        systemctl is-active --quiet ${lib.escapeShellArg service} \
          || fail "core VM service ${service} is not active"
      '') vmServices}

      ${lib.concatMapStringsSep "\n" (
        name:
        lib.optionalString (bootCheck name != null) ''
          ${bootCheck name} || fail "guest ${name} did not become ready"
        ''
      ) vmNames}

      generation=""
      read -r -a kernel_cmdline < /proc/cmdline
      for arg in "''${kernel_cmdline[@]}"; do
        case "$arg" in ghaf.generation=*) generation="''${arg#*=}" ;; esac
      done
      [[ "$generation" =~ ^[1-9][0-9]*$ ]] || fail "missing or invalid ghaf.generation"

      accepted=${lib.escapeShellArg cfg.acceptedGenerationFile}
      accepted_generation=0
      if [[ -e "$accepted" ]]; then
        if ! accepted_generation=$(< "$accepted"); then
          fail "accepted generation state is unreadable"
        fi
        [[ "$accepted_generation" =~ ^[1-9][0-9]*$ ]] \
          || fail "accepted generation state is invalid"
      fi

      promote_current_entry() {
        current_entry="$current_stub"
        if [[ "$current_entry" =~ ^(.+)\+[0-9]+(-[0-9]+)?\.efi$ ]]; then
          current_entry="''${BASH_REMATCH[1]}.efi"
        fi
        [[ "$current_entry" == *.efi ]] \
          || fail "cannot identify the healthy boot entry"
        "$bootctl" set-default "$current_entry" \
          || fail "could not promote the healthy boot entry"
      }

      persist_accepted_generation() {
        install -d -m 0700 "$(dirname "$accepted")" \
          || fail "could not create accepted generation state directory"
        printf '%s\n' "$generation" > "$accepted.tmp" \
          || fail "could not write accepted generation state"
        chmod 0600 "$accepted.tmp" \
          || fail "could not protect accepted generation state"
        sync -f "$accepted.tmp" \
          || fail "could not sync accepted generation state"
        mv "$accepted.tmp" "$accepted" \
          || fail "could not publish accepted generation state"
        sync -f "$(dirname "$accepted")" \
          || fail "could not sync accepted generation state directory"
      }

      bless_trial_last() {
        if $trial_boot; then
          "$bless_boot" good \
            || fail "systemd could not bless the trial boot"
        fi
      }

      if (( generation < accepted_generation )); then
        echo "ghaf-boot-health: healthy fallback generation $generation; accepted generation remains $accepted_generation"
        exit 0
      fi
      if (( generation == accepted_generation )); then
        # A previous health run may have persisted acceptance and then failed
        # before blessing. Re-run the recoverable promotion and finish the
        # still-counted trial instead of exhausting its remaining attempts.
        if $trial_boot; then
          promote_current_entry
          bless_trial_last
          echo "ghaf-boot-health: generation $generation acceptance finalized"
          exit 0
        fi
        echo "ghaf-boot-health: generation $generation remains healthy"
        exit 0
      fi

      promote_current_entry
      persist_accepted_generation
      # Bless last: this disarms automatic boot-counting rollback. If it fails,
      # the equality path above safely retries finalization on the next boot.
      bless_trial_last
      echo "ghaf-boot-health: generation $generation accepted"
    '';
  };
in
{
  options.ghaf.boot-health = {
    enable = lib.mkEnableOption "health-gated systemd-boot A/B trial blessing";
    luksMapper = lib.mkOption {
      type = lib.types.str;
      default = "crypted";
      description = "Active outer LUKS mapper required before blessing a generation.";
    };
    verityMapper = lib.mkOption {
      type = lib.types.str;
      default = "nix-store";
    };
    acceptedGenerationFile = lib.mkOption {
      type = lib.types.str;
      default = "/persist/common/ota/accepted-generation";
    };
    requiredVmNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default =
        config.ghaf.common.systemHosts
        ++ lib.optional (config.ghaf.common.adminHost != null) config.ghaf.common.adminHost
        ++ lib.filter (name: bootCheck name != null) (lib.attrNames config.microvm.vms);
      defaultText = lib.literalExpression ''
        System VMs, AdminVM and external guests with a boot check
      '';
      description = ''
        Core system and administration MicroVMs that must be active before a
        trial generation is blessed. AppVMs are deliberately excluded.
      '';
    };
    debugUnhealthyMicrovm = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Debug-only nonexistent MicroVM name used to exercise trial-boot rollback.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.debugUnhealthyMicrovm == null || config.ghaf.profiles.debug.enable;
        message = "ghaf.boot-health.debugUnhealthyMicrovm is restricted to debug images";
      }
      {
        assertion = lib.all (name: builtins.hasAttr name config.microvm.vms) cfg.requiredVmNames;
        message = "ghaf.boot-health.requiredVmNames contains a VM that is not configured";
      }
    ];
    # The generic systemd service blesses solely on reaching boot-complete.
    # Ghaf needs the stricter storage and MicroVM health gate above.
    systemd.services.systemd-bless-boot.enable = false;
    systemd.services.ghaf-boot-health = {
      description = "Validate and bless a Ghaf A/B trial boot";
      wantedBy = [ "multi-user.target" ];
      after = [
        "cryptsetup.target"
        "boot.mount"
        "persist.mount"
      ]
      ++ vmServices;
      # microvms.target also waits for interactive login and AppVM startup.
      wants = [ "persist.mount" ] ++ vmServices;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe health;
        TimeoutStartSec = "10min";
      };
    };
    environment.systemPackages = [ health ];
  };
}
