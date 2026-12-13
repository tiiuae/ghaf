# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

IMAGE_FSTYPES = "ext4"
require recipes-core/images/core-image-minimal.bb
inherit features_check
REQUIRED_DISTRO_FEATURES = "systemd"

SUMMARY = "Read-only Ghaf guest with persistent application data"
IMAGE_FEATURES = "read-only-rootfs"
EXTRA_IMAGE_FEATURES = ""
IMAGE_INSTALL:append = " ghaf-guest givc-agent"

# The host supplies the kernel. A systemd recommendation otherwise pulls in
# the qemuarm64 kernel and its matching module.
BAD_RECOMMENDATIONS += "kernel-module-*"
KERNEL_DEPLOY_DEPEND = ""
