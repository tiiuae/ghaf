# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

require ghaf-image-minimal.bb
SUMMARY = "Ghaf Wayland guest with a GIVC-launchable sound test"
IMAGE_INSTALL:append = " ghaf-graphics"
