# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

SUMMARY = "Ghaf Yocto guest reference application"
LICENSE = "Apache-2.0"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/Apache-2.0;md5=89aea4e17d99a7cacdbeed46a0096b10"

inherit features_check systemd
REQUIRED_DISTRO_FEATURES = "systemd"

SRC_URI = "file://guest.sh file://ghaf-guest.service file://ghaf-network file://data.mount"
SYSTEMD_SERVICE:${PN} = "ghaf-guest.service data.mount"
FILES:${PN} += "/data ${systemd_unitdir}/system-generators/ghaf-network"

do_install() {
    install -d ${D}/data
    install -Dm0755 ${WORKDIR}/ghaf-network ${D}${systemd_unitdir}/system-generators/ghaf-network
    install -Dm0644 ${WORKDIR}/data.mount ${D}${systemd_system_unitdir}/data.mount
    install -Dm0755 ${WORKDIR}/guest.sh ${D}${bindir}/ghaf-guest
    install -Dm0644 ${WORKDIR}/ghaf-guest.service ${D}${systemd_system_unitdir}/ghaf-guest.service
}
