#!/usr/bin/env python3
"""配置 macOS 自动登录：从加密卷的 password.txt 生成 /etc/kcpassword。

用法（root）：python3 setup_autologin.py install|status|remove

kcpassword 是 macOS 自动登录的经典混淆格式：
  密文[i] = 明文[i] XOR KEY[i % 12]，长度补齐到 12 的倍数。
这不是加密，只是混淆；权限必须为 root:wheel 0600。
"""
import os
import sys
import plistlib

KEY = bytes([0x7D, 0x89, 0x52, 0x23, 0xD2, 0xBC, 0xDD, 0xEA, 0xA3, 0xB9, 0x1C, 0x2E])
PW = "/private/var/db/fpctid/store/password.txt"
KC = "/etc/kcpassword"
PREFS = "/Library/Preferences/com.apple.loginwindow.plist"
BAK = "/Library/Preferences/com.apple.loginwindow.plist.fpcbak"
USER = os.environ.get("SUDO_USER") or os.environ.get("USER") or ""


def read_password():
    with open(PW, "rb") as f:
        raw = f.read()
    # 去掉结尾换行（如果有），密码本体不含换行
    if raw.endswith(b"\n"):
        raw = raw[:-1]
    if raw.endswith(b"\r"):
        raw = raw[:-1]
    if not raw:
        raise SystemExit("密码文件为空，拒绝继续")
    return raw


def encode(pw):
    n = ((len(pw) + 11) // 12) * 12
    out = bytearray(n)
    for i in range(n):
        p = pw[i] if i < len(pw) else 0
        out[i] = p ^ KEY[i % 12]
    return bytes(out)


def install():
    if os.geteuid() != 0:
        raise SystemExit("需要 root")

    pw = read_password()
    cipher = encode(pw)

    # 备份 plist（只备份一次，绝不覆盖已有干净备份）
    if os.path.exists(PREFS) and not os.path.exists(BAK):
        with open(PREFS, "rb") as f:
            data = f.read()
        with open(BAK, "wb") as f:
            f.write(data)
        os.chmod(BAK, 0o600)
        print(f"已备份: {BAK}")

    # 写 kcpassword
    tmp = KC + ".tmp"
    with open(tmp, "wb") as f:
        f.write(cipher)
    os.chmod(tmp, 0o600)
    os.chown(tmp, 0, 0)
    os.replace(tmp, KC)
    print(f"已写入 {KC} ({len(cipher)} 字节，权限 600)")

    # 设置自动登录用户（用 plistlib 直接改，避免 defaults 缓存问题）
    with open(PREFS, "rb") as f:
        prefs = plistlib.load(f)
    prefs["autoLoginUser"] = USER
    with open(PREFS, "wb") as f:
        plistlib.dump(prefs, f)
    os.chmod(PREFS, 0o644)
    print(f"已设置 autoLoginUser = {USER}")


def remove():
    if os.geteuid() != 0:
        raise SystemExit("需要 root")
    removed = []
    if os.path.exists(KC):
        os.remove(KC)
        removed.append(KC)
    with open(PREFS, "rb") as f:
        prefs = plistlib.load(f)
    if "autoLoginUser" in prefs:
        del prefs["autoLoginUser"]
        with open(PREFS, "wb") as f:
            plistlib.dump(prefs, f)
        removed.append("autoLoginUser")
    print("已移除: " + (", ".join(removed) if removed else "无"))


def status():
    print("kcpassword: " + ("存在" if os.path.exists(KC) else "不存在"))
    if os.path.exists(KC):
        st = os.stat(KC)
        print(f"  权限={oct(st.st_mode & 0o777)} uid={st.st_uid} size={st.st_size}")
    if os.path.exists(PREFS):
        with open(PREFS, "rb") as f:
            prefs = plistlib.load(f)
        print("autoLoginUser: " + str(prefs.get("autoLoginUser", "未设置")))
    else:
        print("loginwindow plist 不存在")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    {"install": install, "remove": remove, "status": status}.get(cmd, status)()
