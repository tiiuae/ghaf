# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0

SUMMARY = "Ghaf inter-VM communication agent"
HOMEPAGE = "https://github.com/tiiuae/ghaf-givc"
LICENSE = "Apache-2.0"
LIC_FILES_CHKSUM = "file://LICENSE;md5=86d3f3a95c324c9479bd8986968f4327"

inherit features_check goarch systemd
REQUIRED_DISTRO_FEATURES = "systemd"
DEPENDS = "systemd"
SYSTEMD_SERVICE:${PN} = "givc-yocto-vm.service"
FILES:${PN} += "${systemd_system_unitdir}/ghaf-crosvm-poweroff.service"

# Keep the agent in sync with the givc input in Ghaf's flake.lock.
SRCREV = "f24cfe71a37ee0e175d34c298f77ac7a4e8812bc"
SRC_URI = "git://github.com/tiiuae/ghaf-givc.git;protocol=https;branch=main \
           file://givc-yocto-vm.service file://ghaf-crosvm-poweroff.service"
S = "${WORKDIR}/git"

# Scarthgap ships Go 1.22. Only this recipe needs Go 1.26.
SRC_URI += "https://dl.google.com/go/go1.26.10.${BUILD_GOOS}-${BUILD_GOARCH}.tar.gz;name=go_${BUILD_GOTUPLE}"
SRC_URI[go_linux_amd64.sha256sum] = "ccfe7ae822d2c2f41f4fe7c956199967a4dac22d0ee0d2b2bfdb440aab3b20c5"
SRC_URI[go_linux_arm64.sha256sum] = "3f4227ce7b206a513e794f1393adb473a07b46e94d18bd15d1c684bbb7319797"
require givc-agent-modules.inc

do_compile() {
    export GOROOT="${WORKDIR}/go" GOTOOLCHAIN=local
    export GOCACHE="${WORKDIR}/go-cache" GOMODCACHE="${WORKDIR}/go-mod"
    export GOPROXY="file://${WORKDIR}/proxy"
    export GOOS="${TARGET_GOOS}" GOARCH="${TARGET_GOARCH}"
    export CGO_ENABLED=1 CGO_CFLAGS="${CFLAGS}" CGO_LDFLAGS="${LDFLAGS}"
    ${WORKDIR}/go/bin/go build -mod=readonly -modcacherw -trimpath -buildvcs=false \
        ${@oe.utils.parallel_make_argument(d, '-p %d')} -buildmode=pie -ldflags="-linkmode=external" \
        -o givc-agent ./modules/cmd/givc-agent
}

do_install() {
    install -Dm0755 givc-agent ${D}${bindir}/givc-agent
    install -Dm0644 ${WORKDIR}/givc-yocto-vm.service ${D}${systemd_system_unitdir}/givc-yocto-vm.service
    install -Dm0644 ${WORKDIR}/ghaf-crosvm-poweroff.service ${D}${systemd_system_unitdir}/ghaf-crosvm-poweroff.service
}
