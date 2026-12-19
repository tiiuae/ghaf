# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  lib,
  config,
  ...
}:
let
  cfg = config.ghaf.virtualization.microvm.idsvm.trafficAnalysis;
  isIdsVm = config.networking.hostName == "ids-vm";
in
{
  _file = ./suricata.nix;

  config = lib.mkIf (cfg.enable && cfg.tool == "suricata" && isIdsVm) {
    services.suricata = {
      enable = true;

      # Fetched at runtime, never shipped in the image, so ghaf does not
      # redistribute the copyleft-licensed sets.
      enabledSources = [
        "et/open"
        "abuse.ch/feodotracker"
        "abuse.ch/sslbl-blacklist"
        "ipfire/dbl"
        "julioliraup/antiphishing"
        "oisf/trafficid"
      ];
      # Keep only Major and Critical signatures, and only client-side ones.
      disabledRules = [
        "metadata: signature_severity minor"
        "metadata: signature_severity informational"
        "metadata: signature_severity unknown"
        "group:emerging-web_server.rules"
        "group:emerging-web_specific_apps.rules"
        "group:emerging-sql.rules"
        "group:emerging-hunting.rules"
        "group:emerging-shellcode.rules"
        "group:emerging-info.rules"
        # Suricata's own event rules: flow-head cuts flows mid-stream, so the
        # stream events would fire on every truncated flow.
        "group:*-events.rules"
        "group:files.rules"
        # Informational and retired signatures in other groups still carry a Major tag.
        "re:msg:\"ET (INFO|RETIRED)"
      ];
      reloadOnRulesetUpdate = true;

      settings = {
        af-packet = [
          {
            interface = "mirror";
            checksum-checks = "no";
          }
        ];
        # Mirrored copies keep the sender's offloaded, unfilled checksums.
        stream.checksum-validation = "no";
        # IDS mode inspects data once the peer ACKs it, and flow-head may cut the peer.
        stream.inline = "yes";
        host-mode = "sniffer-only";
        # The default under /var/lib only exists after the first rule download.
        classification-file = "${config.services.suricata.package}/etc/suricata/classification.config";
        detect = {
          # Reuse the compiled pattern matchers across boots instead of rebuilding them.
          sgh-mpm-caching = "yes";
          sgh-mpm-caching-path = "/var/lib/suricata/cache";
        };
        app-layer.protocols = {
          tls = {
            enabled = "yes";
            ja3-fingerprints = "yes";
            ja4-fingerprints = "yes";
          };
          quic = {
            enabled = "yes";
            ja4-fingerprints = "yes";
          };
        };
        outputs = [
          {
            eve-log = {
              enabled = true;
              filetype = "regular";
              filename = "eve.json";
              types = [
                "alert"
                "flow"
                "dns"
                { tls.extended = "yes"; }
                "http"
                "quic"
              ];
            };
          }
          {
            # One readable line per alert in the journal, alongside the full record in eve.json.
            syslog = {
              enabled = true;
              identity = "suricata-alert";
              facility = "local5";
            };
          }
        ];
      };
    };

    # Suricata refuses to start without a rule file, so an offline first boot
    # gets an empty one; the first suricata-update run fills it and reloads.
    systemd.tmpfiles.rules = [
      "f /var/lib/suricata/rules/suricata.rules 0644 suricata suricata -"
      "d /var/lib/suricata/cache 0755 suricata suricata -"
    ];

    systemd.services.suricata.serviceConfig = {
      # The unit's ProtectSystem=strict leaves only the log dir writable.
      ReadWritePaths = [ "/var/lib/suricata/cache" ];
      # The -T check alone takes ~90s on the Orin with an empty cache, the default limit.
      TimeoutStartSec = "3min";
    };

    # ids-vm has no uplink at boot, and the timer would only retry a day later.
    systemd.services.suricata-update = {
      startLimitIntervalSec = 0;
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "5min";
      };
    };

    ghaf.storagevm.directories = [
      {
        directory = "/var/lib/suricata";
        user = "suricata";
        group = "suricata";
        mode = "0755";
      }
      {
        directory = "/var/log/suricata";
        user = "suricata";
        group = "suricata";
        mode = "0755";
      }
    ];

    services.logrotate.settings.suricata = {
      files = "/var/log/suricata/*.log /var/log/suricata/*.json";
      frequency = "daily";
      rotate = 7;
      compress = true;
      missingok = true;
      notifempty = true;
      copytruncate = true;
    };
  };
}
