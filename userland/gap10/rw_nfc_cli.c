#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include "rw_nfc_core.h"

static int
nfc_ipc_send(const char *cmd, char *resp, size_t cap)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -errno;
    }
    struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    if (strlen(RW_NFC_SOCK_PATH) >= sizeof(sa.sun_path)) {
        (void)close(fd);
        return -ENAMETOOLONG;
    }
    strncpy(sa.sun_path, RW_NFC_SOCK_PATH, sizeof(sa.sun_path) - 1u);
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        int err = -errno;
        (void)close(fd);
        return err;
    }
    char line[560];
    int n = snprintf(line, sizeof(line), "%s\n", cmd);
    if (n <= 0 || write(fd, line, (size_t)n) != n) {
        int err = -errno;
        (void)close(fd);
        return err;
    }
    ssize_t r = read(fd, resp, cap - 1u);
    (void)close(fd);
    if (r <= 0) {
        return -EIO;
    }
    resp[r] = '\0';
    return 0;
}

int
main(int argc, char **argv)
{
    char resp[1024];
    char cmd[520];
    const char *sub = (argc >= 2) ? argv[1] : "status";

    if (strcmp(sub, "status") == 0) {
        int rc = nfc_ipc_send("STATUS", resp, sizeof(resp));
        if (rc != 0) {
            printf("{\"ok\":false,\"error\":\"daemon_unreachable\",\"rc\":%d,\"sock\":\"%s\"}\n", rc, RW_NFC_SOCK_PATH);
            return 1;
        }
        fputs(resp, stdout);
        return 0;
    }
    if (strcmp(sub, "scan") == 0 || strcmp(sub, "read-ndef") == 0) {
        int rc = nfc_ipc_send("TAG", resp, sizeof(resp));
        if (rc != 0) {
            fprintf(stderr, "rw-nfc: ipc error %d\n", rc);
            return 1;
        }
        fputs(resp, stdout);
        return (strstr(resp, "\"uid\":\"") != NULL || strstr(resp, "\"ok\":true") != NULL) ? 0 : 2;
    }
    if (strcmp(sub, "write-uri") == 0 && argc >= 3) {
        snprintf(cmd, sizeof(cmd), "WRITE_URI %s", argv[2]);
        int rc = nfc_ipc_send(cmd, resp, sizeof(resp));
        if (rc != 0) return 1;
        fputs(resp, stdout);
        return strstr(resp, "\"ok\":true") != NULL ? 0 : 2;
    }
    if (strcmp(sub, "write-text") == 0 && argc >= 3) {
        snprintf(cmd, sizeof(cmd), "WRITE_TEXT %s", argv[2]);
        int rc = nfc_ipc_send(cmd, resp, sizeof(resp));
        if (rc != 0) return 1;
        fputs(resp, stdout);
        return strstr(resp, "\"ok\":true") != NULL ? 0 : 2;
    }
    if (strcmp(sub, "off") == 0) {
        int rc = nfc_ipc_send("DEACTIVATE", resp, sizeof(resp));
        if (rc != 0) return 1;
        fputs(resp, stdout);
        return 0;
    }
    fprintf(stderr, "usage: rw-nfc <status|scan|read-ndef|write-uri <url>|write-text <txt>|off>\n");
    return 2;
}
