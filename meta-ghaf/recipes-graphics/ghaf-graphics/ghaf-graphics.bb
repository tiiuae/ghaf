# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

SUMMARY = "Unprivileged Ghaf Wayland applications and playback over vsock"
LICENSE = "Apache-2.0"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/Apache-2.0;md5=89aea4e17d99a7cacdbeed46a0096b10"

inherit features_check pkgconfig useradd
REQUIRED_DISTRO_FEATURES = "wayland alsa systemd"
DEPENDS = "libsdl2 alsa-lib"
# SDL loads its Wayland, EGL and ALSA backends dynamically. Ghaf supplies the
# matching Waypipe executable and transport modules with the guest kernel.
RDEPENDS:${PN} = "givc-agent util-linux-setpriv kmod libgcc lz4 libzstd \
    wayland libxkbcommon xkeyboard-config libegl-mesa libgles2-mesa mesa-megadriver \
    alsa-lib socat"

USERADD_PACKAGES = "${PN}"
USERADD_PARAM:${PN} = "--system --user-group --no-create-home --home-dir /run/ghaf-app --shell /sbin/nologin ghaf-app"

SRC_URI = "file://ghaf-run-waypipe file://yocto-chime.c;subdir=${BP} file://graphics.conf"
FILES:${PN} += "${systemd_system_unitdir}/givc-yocto-vm.service.d ${nonarch_libdir}/tmpfiles.d"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} yocto-chime.c -o yocto-chime $(pkg-config --cflags --libs sdl2 alsa) -lm
}

do_install() {
    install -Dm0755 yocto-chime ${D}${bindir}/yocto-chime
    install -Dm0755 ${WORKDIR}/ghaf-run-waypipe ${D}${bindir}/ghaf-run-waypipe
    install -Dm0644 ${WORKDIR}/graphics.conf ${D}${systemd_system_unitdir}/givc-yocto-vm.service.d/graphics.conf
    install -d ${D}${nonarch_libdir}/tmpfiles.d
    echo "d /run/ghaf-app 0700 ghaf-app ghaf-app -" > ${D}${nonarch_libdir}/tmpfiles.d/ghaf-app.conf
}
