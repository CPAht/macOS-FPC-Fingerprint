/*
 * fpcauth.c — 认证客户端（守护进程连通性自检 / 手动测试）
 *   fpcauth           一次性认证
 *   fpcauth ping      仅测守护进程是否在线
 */
#include "fpcproto.h"
#include <stdlib.h>

int main(int argc, char **argv)
{
    int ping = (argc > 1 && strcmp(argv[1], "ping") == 0);

    int fd = fpc_connect(ping ? 2000 : 20000);
    if (fd < 0) {
        fprintf(stderr, "连不上守护进程 %s: %s\n", FPC_SOCK_PATH, strerror(errno));
        return 3;
    }

    char resp[256];
    if (fpc_roundtrip(fd, ping ? "PING" : "AUTH 12", resp, sizeof resp) != 0) {
        fprintf(stderr, "通信失败\n");
        close(fd);
        return 3;
    }
    close(fd);

    printf("%s\n", resp);
    if (ping) return strncmp(resp, "OK", 2) == 0 ? 0 : 1;
    return strncmp(resp, "OK", 2) == 0 ? 0 : 1;
}
