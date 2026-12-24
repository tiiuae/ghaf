# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  options,
  ...
}:
let
  inherit (lib)
    mkIf
    mkEnableOption
    mkOption
    types
    optionalString
    optionals
    optionalAttrs
    ;
  inherit (lib.strings) hasPrefix;
  cfg = config.ghaf.logging.server;
  alloyHardening = import ../systemd/hardened-configs/alloy.nix;
  dynHostEnabled = config.ghaf.identity.vmHostNameSetter.enable or false;
  givcEnabled = config.ghaf.givc.enable;
  givcHostEnabled = config.ghaf.givc.host.enable;
  needsGivcMount = givcEnabled && !givcHostEnabled;
  hasStructuredJournald = options.services.journald ? settings;
  # Unsynchronized boot timestamps must not expire before startup import reads them.
  maxRetention =
    if cfg.startupLogImport.enable then "0" else config.ghaf.logging.journalRetention.maxRetention;
  # Journal hash tables are sized from the per-file limit, even for small files.
  maxFileSize = if cfg.startupLogImport.enable then "16M" else "100M";
  journalProducers = lib.remove config.networking.hostName (
    builtins.attrNames config.ghaf.networking.hosts
  );
  flatten_services = "^(app|dbus|givc|initrd|logrotate|logseald|network|nix|nss|run|session|spire|ssh|sysroot|systemd-ask-password|systemd-fsck|systemd-journal|systemd-networkd|systemd-tmpfiles|systemd-udevd|tmp|user|var|waypipe).+";
  journalRelabelRules = ''
    // Populate service_name before Loki falls back to the journal source job.
    // Later rules are more specific and override earlier fallback values.
    rule {
      source_labels = ["__journal__comm"]
      target_label  = "service_name"
      regex         = "(.+)"
    }
    rule {
      source_labels = ["__journal_syslog_identifier"]
      target_label  = "service_name"
      regex         = "(.+)"
    }
    rule {
      source_labels = ["__journal__systemd_user_unit"]
      target_label  = "service_name"
      regex         = "(.+)"
    }
    rule {
      source_labels = ["__journal__systemd_unit"]
      target_label  = "service_name"
      regex         = "(.+)"
    }
    rule {
      source_labels = ["__journal_user_unit"]
      target_label  = "service_name"
      regex         = "(.+)"
    }
    rule {
      source_labels = ["__journal_unit"]
      target_label  = "service_name"
      regex         = "(.+)"
    }
    rule {
      source_labels = ["__journal__transport"]
      target_label  = "transport"
    }
    ${optionalString cfg.startupLogImport.enable ''
      rule {
        source_labels = ["__journal__systemd_unit", "__journal_ghaf_startup_log"]
        regex = "ghaf-startup-log-import\\.service;1"
        target_label = "log_path"
        replacement = "startup"
      }
      rule {
        source_labels = ["log_path"]
        regex = "startup"
        target_label = "time_status"
        replacement = "unsynchronized"
      }
      rule {
        source_labels = ["log_path", "__journal_ghaf_startup_service"]
        regex = "startup;(.*)"
        target_label = "service_name"
      }
      rule {
        source_labels = ["log_path", "__journal_ghaf_startup_transport"]
        regex = "startup;(.*)"
        target_label = "transport"
      }
    ''}
    // Preserve the original service name.
    rule {
      source_labels = ["service_name"]
      target_label = "service_name_full"
      regex = "(.+)"
    }
    rule {
      source_labels = ["service_name"]
      regex         = "${flatten_services}"
      target_label  = "service_name"
      replacement   = "$1"
    }
  '';
  hasGhafFw = options ? ghaf.firewall;
in
{
  _file = ./alloy-server.nix;

  options.ghaf.logging.server = {
    enable = mkEnableOption "Alloy log forwarder on the logging server";

    endpoint = mkOption {
      description = ''
        Assign remote Loki endpoint URL to the alloy.service running in
        admin-vm. This endpoint URL includes protocol, upstream address,
        and port.
      '';
      type = types.nullOr types.str;
      default = null;
    };

    identifierFilePath = mkOption {
      description = ''
        This configuration option used to specify the identifier file path.
        The identifier file will be text file which have unique identification
        value per machine so that when logs will be uploaded to cloud
        we can identify its origin.
      '';
      type = types.nullOr types.path;
      example = "/etc/common/device-id";
      default = "/etc/common/device-id";
    };

    tls = {
      remoteCAFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Optional CA bundle used ONLY for server→REMOTE (Grafana Loki) TLS verification.";
      };
      certFile = mkOption {
        type = types.nullOr types.path;
        default = "/etc/givc/cert.pem";
        description = "Client certificate (PEM) used for mTLS to remote Loki.";
      };
      keyFile = mkOption {
        type = types.nullOr types.path;
        default = "/etc/givc/key.pem";
        description = "Client private key (PEM) used for mTLS to remote Loki.";
      };

      # Connection options
      serverName = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Expected TLS server_name (SNI), e.g., loki.example.com (optional).";
      };
      minVersion = mkOption {
        type = types.nullOr (
          types.enum [
            "TLS12"
            "TLS13"
          ]
        );
        default = "TLS12";
        description = "Minimum TLS version for the outbound connection.";
      };
    };
  };

  config = mkIf config.ghaf.logging.server.enable {

    assertions = [
      {
        assertion = cfg.endpoint != null;
        message = "Please provide endpoint URL for the Alloy log forwarder, or disable the module.";
      }
      {
        assertion = cfg.identifierFilePath != null;
        message = "Please provide the identifierFilePath for logs aggregator server, or disable the module.";
      }
      {
        assertion = (cfg.tls.certFile != null) && (cfg.tls.keyFile != null);
        message = "Please set ghaf.logging.server.tls.certFile and tls.keyFile.";
      }
      {
        assertion = hasPrefix "https://" (cfg.endpoint or "");
        message = "Endpoint must start with https://";
      }
    ];

    # Local journal retention for admin-vm's own logs
    services = {
      journald =
        if hasStructuredJournald then
          {
            settings.Journal = mkIf config.ghaf.logging.journalRetention.enable {
              MaxRetentionSec = maxRetention;
              MaxFileSec = config.ghaf.logging.journalRetention.MaxFileSec;
              SyncIntervalSec = config.ghaf.logging.journalRetention.syncInterval;
              SystemMaxUse = config.ghaf.logging.journalRetention.maxDiskUsage;
              SystemMaxFileSize = maxFileSize;
              # Scale the file-count cap to preserve the previous nominal capacity.
              SystemMaxFiles = mkIf cfg.startupLogImport.enable "625";
              Compress = mkIf cfg.startupLogImport.enable "128";
              Storage = "persistent";
            };
          }
        else
          {
            extraConfig = mkIf config.ghaf.logging.journalRetention.enable ''
              MaxRetentionSec=${maxRetention}
              MaxFileSec=${config.ghaf.logging.journalRetention.MaxFileSec}
              SyncIntervalSec=${config.ghaf.logging.journalRetention.syncInterval}
              SystemMaxUse=${config.ghaf.logging.journalRetention.maxDiskUsage}
              SystemMaxFileSize=${maxFileSize}
              ${optionalString cfg.startupLogImport.enable ''
                SystemMaxFiles=625
                Compress=128
              ''}
              Storage=persistent
            '';
          };

      alloy = {
        enable = true;
        # alloy only accepts the loki.write WAL block at experimental stability.
        extraFlags = [ "--stability.level=experimental" ];
      };
    };

    environment.etc = {
      "loki/pass" = {
        text = "ghaf";
      };

      "alloy/logs-aggregator.alloy" = {
        text = ''
          local.file "macAddress" {
            // Alloy service can read file in this specific location
            filename = "${cfg.identifierFilePath}"
          }

          // TLS materials arrive via systemd credentials
          local.file "tls_cert" {
            filename = sys.env("CREDENTIALS_DIRECTORY") + "/loki_cert"
          }
          local.file "tls_key" {
            filename = sys.env("CREDENTIALS_DIRECTORY") + "/loki_key"
          }
          ${optionalString (cfg.tls.remoteCAFile != null) ''
            local.file "remote_ca" {
              filename = sys.env("CREDENTIALS_DIRECTORY") + "/remote_ca"
            }
          ''}
          discovery.relabel "adminJournal" {
            targets = []
            ${journalRelabelRules}
          }

          loki.process "system" {
            forward_to = [loki.write.remote.receiver]
            ${optionalString cfg.startupLogImport.enable ''
              stage.match {
                selector = "{log_path!=\"startup\"}"
                stage.drop {
                  older_than = "15m"
                }
              }
            ''}
            ${optionalString (!cfg.startupLogImport.enable) ''
              stage.drop {
                older_than = "15m"
              }
            ''}
            stage.drop {
              expression = "(GatewayAuthenticator::login|Gateway login succeeded|csd-wrapper|nmcli)"
            }
            stage.structured_metadata {
              values = {
                service_name_full = "",
              }
            }
          }
          discovery.relabel "authenticatedJournal" {
            targets = []
            ${journalRelabelRules}
            rule {
              source_labels = ["__journal__ghaf_source"]
              regex = "${lib.concatStringsSep "|" journalProducers}"
              action = "keep"
            }
            rule {
              source_labels = ["__journal__ghaf_source"]
              target_label = "host"
            }
          }
          ${
            if cfg.startupLogImport.enable then
              # Match before seeking: different producers' clock jumps interleave in the shared journal.
              lib.concatMapStringsSep "\n" (source: ''
                loki.source.journal "authenticated_${lib.replaceStrings [ "-" ] [ "_" ] source}" {
                  path          = "/var/log/ghaf-journal/shared"
                  matches       = "_GHAF_SOURCE=${source}"
                  labels        = { job = "loki.source.journal.authenticated" }
                  relabel_rules = discovery.relabel.authenticatedJournal.rules
                  max_age       = "168h"
                  forward_to    = [loki.process.system.receiver]
                }
              '') journalProducers
            else
              ''
                loki.source.journal "authenticated" {
                  path          = "/var/log/ghaf-journal/shared"
                  relabel_rules = discovery.relabel.authenticatedJournal.rules
                  max_age       = "168h"
                  forward_to    = [loki.process.system.receiver]
                }
              ''
          }

          local.file "machine_id" {
            filename = "/etc/machine-id"
          }

          loki.source.journal "journal" {
            path          = "/var/log/journal/" + string.trim_space(local.file.machine_id.content)
            labels        = { host = "${config.networking.hostName}" }
            relabel_rules = discovery.relabel.adminJournal.rules
            max_age       = "168h"
            forward_to    = [loki.process.system.receiver]
          }

          loki.write "remote" {
            endpoint {
              url = "${cfg.endpoint}"
              // TODO: To be replaced with stronger authentication method
              basic_auth {
                username = "ghaf"
                password_file = "/etc/loki/pass"
              }

              batch_size          = "256KiB"
              max_backoff_period  = "30s"
              max_backoff_retries = 0
              remote_timeout      = "60s"

              tls_config {
                ${optionalString (cfg.tls.remoteCAFile != null) "ca_pem = local.file.remote_ca.content"}
                cert_pem    = local.file.tls_cert.content
                key_pem     = local.file.tls_key.content
                min_version = "${cfg.tls.minVersion}"
                ${optionalString (cfg.tls.serverName != null) ''server_name = "${cfg.tls.serverName}"''}
              }
            }
            // Write Ahead Log records incoming data and stores it on the local file
            // system in order to guarantee persistence of acknowledged data.
            wal {
              enabled = true
              max_segment_age = "168h"
              drain_timeout = "4s"
            }
            external_labels = { machine = local.file.macAddress.content }
          }
        '';
        # The UNIX file mode bits
        mode = "0644";
      };
    };

    systemd.services.alloy = {
      environment.GOGC = mkIf cfg.startupLogImport.enable (lib.mkDefault "50");

      after = [
        "systemd-journald.service"
      ]
      ++ lib.optionals dynHostEnabled [ "set-dynamic-hostname.service" ]
      ++ lib.optionals givcHostEnabled [ "givc-key-setup.service" ];
      requires = [ "systemd-journald.service" ];
      wants = lib.optionals givcHostEnabled [ "givc-key-setup.service" ];

      unitConfig = lib.optionalAttrs needsGivcMount {
        RequiresMountsFor = [ "/etc/givc" ];
      };

      serviceConfig = (optionalAttrs config.ghaf.systemd.withHardenedConfigs alloyHardening) // {

        SupplementaryGroups = [
          "systemd-journal"
          "adm"
        ];

        # If there is no internet connection , shutdown/reboot will take around 100sec
        # So, to fix that problem we need to add stop timeout
        # https://github.com/grafana/loki/issues/6533
        TimeoutStopSec = 5;

        # Copy certs/keys (and optional remote CA) into /run/credentials/alloy.service/…
        LoadCredential = [
          "loki_cert:${cfg.tls.certFile}"
          "loki_key:${cfg.tls.keyFile}"
        ]
        ++ optionals (cfg.tls.remoteCAFile != null) [
          "remote_ca:${cfg.tls.remoteCAFile}"
        ];
      };
    };

    ghaf = {
      security.audit.extraRules = [
        "-w /etc/alloy/logs-aggregator.alloy -p rwxa -k alloy_server_config"
      ];
    }
    # The Loki push endpoint is HTTPS.
    // lib.optionalAttrs hasGhafFw {
      firewall.allowedTCPPorts = [
        {
          port = 443;
          direction = "output";
        }
      ];
    };
  };
}
