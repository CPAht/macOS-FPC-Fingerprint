/*
 * pamtest.c — 直接调用 PAM 栈，验证 pam_fpc 是否真的能放行
 *   ./pamtest sudo          # 走 /etc/pam.d/sudo（含 sudo_local）
 *   ./pamtest screensaver
 */
#include <security/pam_appl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pwd.h>
#include <unistd.h>

static int conv(int n, const struct pam_message **msg, struct pam_response **resp, void *data)
{
    (void)data;
    struct pam_response *r = calloc(n, sizeof *r);
    if (!r) return PAM_BUF_ERR;
    for (int i = 0; i < n; i++) {
        /* 任何提示都回空串，避免卡在输入 */
        r[i].resp = strdup("");
        r[i].resp_retcode = 0;
    }
    *resp = r;
    return PAM_SUCCESS;
}

int main(int argc, char **argv)
{
    const char *svc = argc > 1 ? argv[1] : "sudo";
    struct passwd *pw = getpwuid(getuid());
    if (!pw) { perror("getpwuid"); return 1; }

    struct pam_conv c = { conv, NULL };
    pam_handle_t *pamh = NULL;
    int rc = pam_start(svc, pw->pw_name, &c, &pamh);
    if (rc != PAM_SUCCESS) { printf("pam_start 失败: %d\n", rc); return 1; }

    rc = pam_authenticate(pamh, 0);
    printf("pam_authenticate(%s) -> %d (%s)\n", svc, rc, pam_strerror(pamh, rc));
    pam_end(pamh, rc);
    return rc == PAM_SUCCESS ? 0 : 2;
}
