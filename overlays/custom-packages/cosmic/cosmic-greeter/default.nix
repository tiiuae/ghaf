# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{ prev }:
prev.cosmic-greeter.overrideAttrs (oldAttrs: {
  patches = oldAttrs.patches ++ [
    ./0001-Replace-fallback-background-with-Ghaf-default.patch
    ./0002-fix-username-handle-empty-usernames.patch
    ./0003-daemon-use-system-config-for-locked-homes.patch
    ./0004-locker-focus-password-entry-on-session-lock-focus.patch
    # TODO: drop once https://github.com/pop-os/cosmic-greeter/pull/611 lands and nixpkgs picks it up.
    ./0005-locker-clear-the-password-prompt-on-unlock.patch
  ];
})
