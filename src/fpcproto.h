/*
 * fpcproto.h — 守护进程与客户端之间的协议
 *
 * 传输：AF_UNIX SOCK_STREAM
 * 请求（一行）：  AUTH <超时秒数>\n   或   PING\n   或   ENROLL <数量>\n
 * 应答（一行）：  OK <score>\n  /  FAIL <原因>\n  /  PONG\n
 */
#ifndef FPCPROTO_H
#define FPCPROTO_H

#define FPC_SOCK_PATH   "/var/run/fpcd.sock"
#define FPC_TPL_DIR     "/usr/local/etc/fpcprint/tpl"
#define FPC_FPCCAP      "/usr/local/bin/fpccap"
#define FPC_THRESHOLD   0.52

#include <sys/types.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>

/* 连接守护进程，超时毫秒。返回 fd 或 -1 */
static inline int fpc_connect(int timeout_ms)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    const char *sp = getenv("FPC_SOCK");
    strlcpy(sa.sun_path, sp && *sp ? sp : FPC_SOCK_PATH, sizeof sa.sun_path);

    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* 发一行，读一行。返回 0 成功 */
static inline int fpc_roundtrip(int fd, const char *req, char *resp, size_t cap)
{
    if (write(fd, req, strlen(req)) < 0) return -1;
    if (write(fd, "\n", 1) < 0) return -1;
    size_t n = 0;
    while (n + 1 < cap) {
        char c;
        ssize_t r = read(fd, &c, 1);
        if (r <= 0) break;
        if (c == '\n') { resp[n] = 0; return 0; }
        resp[n++] = c;
    }
    resp[n] = 0;
    return n > 0 ? 0 : -1;
}

#endif
