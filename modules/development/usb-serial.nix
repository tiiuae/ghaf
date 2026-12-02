# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  config,
  lib,
  pkgs,
  options,
  ...
}:
let
  cfg = config.ghaf.development.usb-serial;
  getty = config.services.getty;
  hasUsbAuthorization = lib.hasAttrByPath [
    "ghaf"
    "hardware"
    "usb"
    "authorization"
    "hostAllow"
  ] options;
  inherit (lib)
    concatMapStrings
    mkEnableOption
    mkIf
    mkMerge
    ;

  # The arguments NixOS's getty module passes to every agetty.
  gettyArgs = [
    "--login-program"
    "${getty.loginProgram}"
    "--issue-file"
    "/etc/issue:/etc/issue.d:/run/issue:/run/issue.d"
  ]
  ++ lib.optionals (getty.autologinUser != null && !getty.autologinOnce) [
    "--autologin"
    getty.autologinUser
  ]
  ++ lib.optionals (getty.loginOptions != null) [
    "--login-options"
    getty.loginOptions
  ];

  # Commonly used USB serial adapters
  usbSerialAdapters = [
    {
      vid = "0403";
      pid = "6001";
    } # FTDI FT232R
    {
      vid = "0403";
      pid = "6010";
    } # FTDI FT2232
    {
      vid = "10c4";
      pid = "ea60";
    } # Silicon Labs CP210x
    {
      vid = "1a86";
      pid = "7523";
    } # WCH CH340
  ];

  usbSerialHostAllow = map (adapter: {
    vendorId = adapter.vid;
    productId = adapter.pid;
  }) usbSerialAdapters;

  mkUdevRule =
    { vid, pid }:
    ''
      ACTION=="add", KERNEL=="ttyUSB[0-9]*", ATTRS{idVendor}=="${vid}", ATTRS{idProduct}=="${pid}", TAG+="systemd", ENV{SYSTEMD_WANTS}+="serial-getty@%k.service"
    '';
in
{
  _file = ./usb-serial.nix;

  options.ghaf.development.usb-serial.enable = mkEnableOption "USB serial connection";

  #TODO Should this be alos bound to only x86?
  config = mkIf cfg.enable (mkMerge [
    {
      # Override the splash default while allowing explicit test settings.
      boot.consoleLogLevel = lib.mkOverride 900 4;

      services.udev.extraRules = concatMapStrings mkUdevRule usbSerialAdapters;

      # Host has no display, its shutdown splash only hides serial output
      systemd.services =
        lib.genAttrs [ "plymouth-halt" "plymouth-kexec" "plymouth-poweroff" "plymouth-reboot" ] (_: {
          enable = false;
        })
        // {
          # NixOS starts serial gettys without a baud rate. Set it on this unit only:
          # services.getty.extraArgs also reaches the VT gettys and corrupts their TERM.
          "serial-getty@" = {
            enable = true;
            serviceConfig.ExecStart = lib.mkForce [
              ""
              "${lib.getExe' pkgs.util-linux "agetty"} ${lib.escapeShellArgs gettyArgs} %I 115200 $TERM"
            ];
          };

          # plymouth-quit disables systemd status, re-enable it for shutdown
          show-shutdown-status = {
            wantedBy = [ "multi-user.target" ];
            after = [ "multi-user.target" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = lib.getExe' pkgs.coreutils "true";
              ExecStop = "${lib.getExe' pkgs.util-linux "kill"} -s RTMIN+20 1";
            };
          };
        };
    }

    (lib.optionalAttrs hasUsbAuthorization {
      ghaf.hardware.usb.authorization.hostAllow = usbSerialHostAllow;
    })
  ]);
}
