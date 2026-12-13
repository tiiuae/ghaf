// SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
// SPDX-License-Identifier: Apache-2.0

#define _GNU_SOURCE
#include <err.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <linux/vm_sockets.h>
#include <unistd.h>

static char *fd_flag(const char *name, int fd)
{
    char *arg;
    if (asprintf(&arg, "-%s=%d", name, fd) < 0)
        err(1, "asprintf");
    return arg;
}

static char *channel(const char *flag, const char *fifo)
{
    int fd = open(fifo, O_RDWR);
    if (fd < 0)
        err(1, "%s", fifo);
    return fd_flag(flag, fd);
}

// The release VM has no OEM unlock operation. The Cuttlefish console
// protocol uses a response bit, a payload length and a single boolean.
static void locked_console(void)
{
    FILE *request = fopen("/tmp/locked.out", "r+");
    FILE *response = fopen("/tmp/locked.in", "r+");
    if (!request || !response)
        err(1, "OEM lock console");
    for (;;) {
        uint32_t header[2];
        if (fread(header, sizeof(header), 1, request) != 1 ||
            header[0] > 3 || header[1] > 1)
            errx(1, "invalid OEM lock command");
        // Fields 0..2 are unlock permissions. Field 3 is the lock state.
        int value = header[0] == 3;
        if (header[1]) {
            if (fgetc(request) == EOF)
                errx(1, "short OEM lock request");
            value = 0;
        }
        header[0] |= UINT32_C(1) << 31;
        header[1] = 1;
        if (fwrite(header, sizeof(header), 1, response) != 1 ||
            fputc(value, response) == EOF || fflush(response))
            err(1, "OEM lock response");
    }
}

int main(int argc, char **argv)
{
    if (argc != 2)
        errx(1, "expected a backend name");

    if (!strcmp(argv[1], "locked"))
        locked_console();

    int management = !strcmp(argv[1], "givc");
    if (management || !strcmp(argv[1], "adb")) {
        // socat's nofork mode passes the accepted vsock on stdin.
        struct sockaddr_vm peer;
        socklen_t len = sizeof(peer);
        char cid[11];
        const char *allowed = getenv(management ? "ANDROID_ADMIN_CID" : "ANDROID_GUI_CID");
        if (!allowed || getpeername(STDIN_FILENO, (struct sockaddr *)&peer, &len) ||
            len != sizeof(peer) || peer.svm_family != AF_VSOCK)
            errx(1, "expected a vsock peer");
        snprintf(cid, sizeof(cid), "%u", peer.svm_cid);
        int local = peer.svm_cid == VMADDR_CID_LOCAL || peer.svm_cid == VMADDR_CID_HOST;
        if (strcmp(allowed, cid) && !(management && local))
            errx(1, "denied Android connection from CID %s", cid);
        execlp("socat", "socat", "STDIO",
               management ? "TCP:127.0.0.1:6521" : "TCP:127.0.0.1:6520", NULL);
        err(1, "socat");
    }

    // Both backends require live control and kernel event descriptors. Keep
    // their peers idle. Ghaf restarts the whole VM and has no snapshot or UI.
    int control[2], events[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, control) || pipe(events))
        err(1, "backend descriptors");
    char *kernel = fd_flag("kernel_events_fd", events[0]);

    if (!strcmp(argv[1], "sensors_simulator")) {
        execlp(argv[1], argv[1], "--device_type=1", kernel,
               fd_flag("webrtc_fd", control[0]),
               channel("control_from_guest_fd", "/tmp/sensors_control.out"),
               channel("control_to_guest_fd", "/tmp/sensors_control.in"),
               channel("data_from_guest_fd", "/tmp/sensors_data.out"),
               channel("data_to_guest_fd", "/tmp/sensors_data.in"), NULL);
    } else if (!strcmp(argv[1], "secure_env")) {
        int ui = socket(AF_UNIX, SOCK_STREAM, 0);
        struct sockaddr_un addr = {.sun_family = AF_UNIX, .sun_path = "/tmp/confui.sock"};
        if (ui < 0 || bind(ui, (struct sockaddr *)&addr, sizeof(addr)) || listen(ui, 1))
            err(1, "confirmation UI socket");

        // The channel suffix describes the guest's end of each FIFO.
#define CHANNELS(name) channel(#name "_fd_in", "/tmp/" #name ".out"), \
                       channel(#name "_fd_out", "/tmp/" #name ".in")
        execlp(argv[1], argv[1], "-keymint_impl=software", "-gatekeeper_impl=software",
               "-oemlock_impl=tpm", "--enable_jcard_simulator=0",
               "-weaver_storage_path=internal/weaver_storage.json", kernel,
               fd_flag("snapshot_control_fd", control[0]), fd_flag("confui_server_fd", ui),
               CHANNELS(keymaster), CHANNELS(gatekeeper), CHANNELS(oemlock),
               CHANNELS(keymint), CHANNELS(jcardsim), CHANNELS(weaver), NULL);
    } else {
        errx(1, "unknown backend %s", argv[1]);
    }
    err(1, "%s", argv[1]);
}
