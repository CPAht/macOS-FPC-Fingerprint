/*
 * fpcacpi.c — ACPI 表 / 设备树体检
 *
 * 三件事：
 *   1. 找到已挂载 EFI 里的 OC/config.plist，列出 ACPI/Add 与实际 .aml 文件；
 *   2. 从 IOKit 枚举 ACPI/PCI 设备节点，给出真实的设备树；
 *   3. 对照「这台机器该有的子系统」查驱动是否绑定，缺了给修复建议。
 *
 * 只读，不写 EFI。输出一行，GUI 自己排版。
 */
#include "fpcacpi.h"
#include "fpcsys.h"

#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/types.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

/* ------------------------------------------------------------------ */
/* 小工具                                                              */
/* ------------------------------------------------------------------ */

typedef struct {
    char *p;
    size_t n;
    size_t cap;
} Buf;

static void binit(Buf *b, char *mem, size_t cap)
{
    b->p = mem; b->n = 0; b->cap = cap;
    if (cap) mem[0] = 0;
}

static void badd(Buf *b, const char *fmt, ...)
{
    if (b->n + 1 >= b->cap) return;
    va_list ap;
    va_start(ap, fmt);
    int w = vsnprintf(b->p + b->n, b->cap - b->n, fmt, ap);
    va_end(ap);
    if (w > 0) {
        b->n += (size_t)w;
        if (b->n >= b->cap) b->n = b->cap - 1;
        b->p[b->n] = 0;
    }
}

/* 字段净化：竖线、分号、井号、换行都会破坏一行协议 */
static void clean_field(const char *in, char *out, size_t n)
{
    size_t j = 0;
    for (size_t i = 0; in && in[i] && j + 1 < n; i++) {
        char c = in[i];
        if (c == '\n' || c == '\r' || c == '\t') c = ' ';
        if (c == '|' || c == ';' || c == '#') c = ',';
        out[j++] = c;
    }
    out[j] = 0;
}

static void cfstr(CFTypeRef v, char *out, size_t n)
{
    out[0] = 0;
    if (!v) return;
    if (CFGetTypeID(v) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)v, out, (CFIndex)n, kCFStringEncodingUTF8);
    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        int iv = 0;
        CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &iv);
        snprintf(out, n, "%d", iv);
    } else if (CFGetTypeID(v) == CFDataGetTypeID()) {
        CFDataRef d = (CFDataRef)v;
        CFIndex len = CFDataGetLength(d);
        const UInt8 *b = CFDataGetBytePtr(d);
        /* _HID / compatible 常是 NUL 结尾的 ASCII，直接按字符串取第一段；
         * 二进制属性才退回十六进制，免得页面上一串 504E5030... */
        CFIndex end = 0;
        int printable = len > 0;
        while (end < len && b[end]) {
            if (b[end] < 32 || b[end] > 126) { printable = 0; break; }
            end++;
        }
        if (printable && end > 0) {
            if (end >= (CFIndex)n) end = (CFIndex)n - 1;
            memcpy(out, b, (size_t)end);
            out[end] = 0;
        } else {
            CFIndex hn = len > 8 ? 8 : len;
            for (CFIndex i = 0; i < hn; i++) snprintf(out + i * 2, n - (size_t)i * 2, "%02X", b[i]);
        }
    }
}

static int str_ieq(const char *a, const char *b)
{
    if (!a || !b) return 0;
    while (*a && *b) {
        char x = *a, y = *b;
        if (x >= 'A' && x <= 'Z') x += 32;
        if (y >= 'A' && y <= 'Z') y += 32;
        if (x != y) return 0;
        a++; b++;
    }
    return *a == 0 && *b == 0;
}

/* ------------------------------------------------------------------ */
/* IOKit 查询                                                          */
/* ------------------------------------------------------------------ */

static int svc_exists(const char *cls)
{
    if (!cls || !*cls) return 0;
    CFMutableDictionaryRef m = IOServiceMatching(cls);
    if (!m) return 0;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, m, &it) != KERN_SUCCESS) return 0;
    int n = 0;
    io_object_t o;
    while ((o = IOIteratorNext(it))) { n++; IOObjectRelease(o); }
    IOObjectRelease(it);
    return n;
}

typedef struct {
    char name[48];
    char cls[40];
} NodeEnt;

static NodeEnt g_nodes[400];
static int g_node_n;

static void add_node(const char *raw, const char *cls)
{
    if (!raw || !*raw) return;
    char name[48];
    size_t i = 0;
    for (; raw[i] && raw[i] != '@' && i + 1 < sizeof name; i++) name[i] = raw[i];
    name[i] = 0;
    if (!name[0]) return;
    /* 过滤 pci1022,1631 这类无意义名字 */
    if (strchr(name, ',') || strchr(name, ':')) return;
    for (int k = 0; k < g_node_n; k++)
        if (strcmp(g_nodes[k].name, name) == 0) {
            if (!g_nodes[k].cls[0]) snprintf(g_nodes[k].cls, sizeof g_nodes[k].cls, "%s", cls);
            return;
        }
    if (g_node_n >= (int)(sizeof g_nodes / sizeof g_nodes[0])) return;
    snprintf(g_nodes[g_node_n].name, sizeof g_nodes[g_node_n].name, "%s", name);
    snprintf(g_nodes[g_node_n].cls, sizeof g_nodes[g_node_n].cls, "%s", cls ? cls : "");
    g_node_n++;
}

static void collect_nodes(void)
{
    static const char *classes[] = { "IOPCIDevice", "IOACPIPlatformDevice", NULL };
    g_node_n = 0;
    for (int c = 0; classes[c]; c++) {
        io_iterator_t it = 0;
        CFMutableDictionaryRef m = IOServiceMatching(classes[c]);
        if (!m || IOServiceGetMatchingServices(kIOMainPortDefault, m, &it) != KERN_SUCCESS) continue;
        io_object_t o;
        while ((o = IOIteratorNext(it))) {
            char name[128] = "";
            IORegistryEntryGetName(o, name);
            if (name[0]) add_node(name, classes[c]);
            IOObjectRelease(o);
        }
        IOObjectRelease(it);
    }
}

/* PCI 设备：照 Hackintool/Sources/Hardware/PCIDevice.swift 的思路，
 * 从 IOPCIDevice 读 vendor-id / device-id / IOService 路径，给黑苹果排驱动用。 */
typedef struct {
    char name[64];
    char path[200];
    char ioname[32];
    unsigned vendor, device;
} PCIEnt;
static PCIEnt g_pci[128];
static int g_pci_n;

static void pci_data_u32(CFTypeRef v, unsigned *out)
{
    *out = 0;
    if (!v || CFGetTypeID(v) != CFDataGetTypeID()) return;
    CFDataRef d = (CFDataRef)v;
    if (CFDataGetLength(d) < 4) return;
    const UInt8 *b = CFDataGetBytePtr(d);
    *out = (unsigned)b[0] | ((unsigned)b[1] << 8);
}

static void collect_pci(void)
{
    g_pci_n = 0;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching("IOPCIDevice"), &it) != KERN_SUCCESS) return;
    io_object_t o;
    while ((o = IOIteratorNext(it)) && g_pci_n < 128) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(o, &props, kCFAllocatorDefault, 0) != KERN_SUCCESS || !props) {
            IOObjectRelease(o); continue;
        }
        PCIEnt *e = &g_pci[g_pci_n];
        memset(e, 0, sizeof *e);
        IORegistryEntryGetName(o, e->name);
        char pathbuf[256] = "";
        if (IORegistryEntryGetPath(o, kIOServicePlane, pathbuf) == KERN_SUCCESS) {
            size_t L = strlen(pathbuf);
            if (L > 190) memmove(pathbuf, pathbuf + L - 190, 191);
            snprintf(e->path, sizeof e->path, "%s", pathbuf);
        }
        pci_data_u32(CFDictionaryGetValue(props, CFSTR("vendor-id")), &e->vendor);
        pci_data_u32(CFDictionaryGetValue(props, CFSTR("device-id")), &e->device);
        CFTypeRef v = CFDictionaryGetValue(props, CFSTR("IOName"));
        if (!v) v = CFDictionaryGetValue(props, CFSTR("name"));
        if (v && CFGetTypeID(v) == CFStringGetTypeID()) cfstr(v, e->ioname, sizeof e->ioname);
        CFRelease(props);
        IOObjectRelease(o);
        if (e->vendor || e->device) g_pci_n++;
    }
    IOObjectRelease(it);
}

static int node_exists(const char *name)
{
    for (int i = 0; i < g_node_n; i++) if (strcmp(g_nodes[i].name, name) == 0) return 1;
    return 0;
}

static void node_prop(const char *name, char *out, size_t n)
{
    out[0] = 0;
    static const char *classes[] = { "IOPCIDevice", "IOACPIPlatformDevice", NULL };
    for (int c = 0; classes[c] && !out[0]; c++) {
        io_iterator_t it = 0;
        CFMutableDictionaryRef m = IOServiceMatching(classes[c]);
        if (!m || IOServiceGetMatchingServices(kIOMainPortDefault, m, &it) != KERN_SUCCESS) continue;
        io_object_t o;
        while ((o = IOIteratorNext(it))) {
            char rn[128] = "";
            IORegistryEntryGetName(o, rn);
            if (!rn[0]) { IOObjectRelease(o); continue; }
            char base[48];
            size_t i = 0;
            for (; rn[i] && rn[i] != '@' && i + 1 < sizeof base; i++) base[i] = rn[i];
            base[i] = 0;
            if (strcmp(base, name) != 0) { IOObjectRelease(o); continue; }

            static const char *keys[] = { "_HID", "compatible", "model", "device_type", NULL };
            for (int k = 0; keys[k] && !out[0]; k++) {
                CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, keys[k], kCFStringEncodingUTF8);
                if (!key) break;
                CFTypeRef v = IORegistryEntryCreateCFProperty(o, key, kCFAllocatorDefault, 0);
                CFRelease(key);
                if (v) {
                    cfstr(v, out, n);
                    CFRelease(v);
                }
            }
            IOObjectRelease(o);
            break;
        }
        IOObjectRelease(it);
    }
}

/* ------------------------------------------------------------------ */
/* 配置与 ACPI 表                                                      */
/* ------------------------------------------------------------------ */

int fpc_find_config(char *out, size_t n)
{
    static const char *fixed[] = {
        "/Volumes/EFI/EFI/OC/config.plist",
        "/Volumes/EFI 1/EFI/OC/config.plist",
        NULL
    };
    for (int i = 0; fixed[i]; i++)
        if (access(fixed[i], R_OK) == 0) { snprintf(out, n, "%s", fixed[i]); return 1; }

    DIR *d = opendir("/Volumes");
    if (!d) return 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        char p[1024];
        snprintf(p, sizeof p, "/Volumes/%s/EFI/OC/config.plist", e->d_name);
        if (access(p, R_OK) == 0) { snprintf(out, n, "%s", p); closedir(d); return 1; }
    }
    closedir(d);
    return 0;
}

typedef struct {
    char name[96];
    int enabled;
    long long size;
    int in_cfg;
    int missing;
} TableEnt;

static int table_cmp(const void *a, const void *b)
{
    return strcmp(((const TableEnt *)a)->name, ((const TableEnt *)b)->name);
}

static CFDictionaryRef dict_at(CFDictionaryRef d, const char *key)
{
    if (!d) return NULL;
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!k) return NULL;
    CFTypeRef v = CFDictionaryGetValue(d, k);
    CFRelease(k);
    if (v && CFGetTypeID(v) == CFDictionaryGetTypeID()) return (CFDictionaryRef)v;
    return NULL;
}

static CFArrayRef array_at(CFDictionaryRef d, const char *key)
{
    if (!d) return NULL;
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!k) return NULL;
    CFTypeRef v = CFDictionaryGetValue(d, k);
    CFRelease(k);
    if (v && CFGetTypeID(v) == CFArrayGetTypeID()) return (CFArrayRef)v;
    return NULL;
}

static CFTypeRef val_at(CFDictionaryRef d, const char *key)
{
    if (!d) return NULL;
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!k) return NULL;
    CFTypeRef v = CFDictionaryGetValue(d, k);
    CFRelease(k);
    return v;
}

static int bool_at(CFDictionaryRef d, const char *key, int dflt)
{
    CFTypeRef v = val_at(d, key);
    if (!v) return dflt;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) return CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    if (CFGetTypeID(v) == CFNumberGetTypeID()) { int i = 0; CFNumberGetValue(v, kCFNumberIntType, &i); return i ? 1 : 0; }
    return dflt;
}

static void cstr_at(CFDictionaryRef d, const char *key, char *out, size_t n)
{
    out[0] = 0;
    CFTypeRef v = val_at(d, key);
    if (v) cfstr(v, out, n);
}

/* ------------------------------------------------------------------ */
/* OpenCore Configurator 风格：config.plist 关键项一览                  */
/* 输出：path|..;;bootargs|..;;sip|..;;secureboot|..;;ocver|..;;kexts|名字:1/0,...
 * 全部字段已净化，可直接用 SplitRecords 解析。                          */
/* ------------------------------------------------------------------ */
int oc_report(int fd)
{
    char path[1024] = {0};
    if (!fpc_find_config(path, sizeof path)) { dprintf(fd, "FAIL no-config\n"); return 1; }

    FILE *fp = fopen(path, "rb");
    if (!fp) { dprintf(fd, "FAIL no-config\n"); return 1; }
    fseek(fp, 0, SEEK_END); long sz = ftell(fp); rewind(fp);
    if (sz <= 0 || sz > 8 * 1024 * 1024) { fclose(fp); dprintf(fd, "FAIL bad-config\n"); return 1; }
    CFMutableDataRef md = CFDataCreateMutable(kCFAllocatorDefault, (CFIndex)sz);
    CFDataSetLength(md, (CFIndex)sz);
    if (fread(CFDataGetMutableBytePtr(md), 1, (size_t)sz, fp) != (size_t)sz) {
        fclose(fp); CFRelease(md); dprintf(fd, "FAIL bad-config\n"); return 1;
    }
    fclose(fp);

    CFPropertyListFormat fmt = kCFPropertyListXMLFormat_v1_0;
    CFErrorRef err = NULL;
    CFPropertyListRef plist = CFPropertyListCreateWithData(kCFAllocatorDefault, md,
                                    kCFPropertyListImmutable, &fmt, &err);
    CFRelease(md);
    if (err) CFRelease(err);
    if (!plist || CFGetTypeID(plist) != CFDictionaryGetTypeID()) {
        if (plist) CFRelease(plist);
        dprintf(fd, "FAIL bad-config\n"); return 1;
    }
    CFDictionaryRef root = (CFDictionaryRef)plist;

    char boot[512] = {0}, sip[64] = {0}, secure[64] = {0}, ocver[64] = {0};
    CFDictionaryRef nv = dict_at(root, "NVRAM");
    CFDictionaryRef add = nv ? dict_at(nv, "Add") : NULL;
    CFDictionaryRef guid = add ? dict_at(add, "7C436110-AB2A-4BBB-A880-FE41995C9F82") : NULL;
    cstr_at(guid, "boot-args", boot, sizeof boot);
    cstr_at(guid, "csr-active-config", sip, sizeof sip);
    CFDictionaryRef misc = dict_at(root, "Misc");
    CFDictionaryRef sec = misc ? dict_at(misc, "Security") : NULL;
    cstr_at(sec, "SecureBootModel", secure, sizeof secure);
    CFDictionaryRef oc = dict_at(root, "OC");
    CFDictionaryRef ocpi = oc ? dict_at(oc, "Runtime") : NULL;
    cstr_at(ocpi, "OCVersion", ocver, sizeof ocver);

    char payload[8192];
    Buf b; binit(&b, payload, sizeof payload);
    char tmp[1024];
    clean_field(path, tmp, sizeof tmp); badd(&b, "path|%s", tmp);
    clean_field(boot, tmp, sizeof tmp); badd(&b, ";;bootargs|%s", tmp);
    clean_field(sip, tmp, sizeof tmp); badd(&b, ";;sip|%s", tmp);
    clean_field(secure, tmp, sizeof tmp); badd(&b, ";;secureboot|%s", tmp);
    clean_field(ocver, tmp, sizeof tmp); badd(&b, ";;ocver|%s", tmp);

    badd(&b, ";;kexts|");
    CFArrayRef kern = array_at(dict_at(root, "Kernel"), "Add");
    int first = 1;
    if (kern) {
        for (CFIndex i = 0; i < CFArrayGetCount(kern); i++) {
            CFTypeRef it = CFArrayGetValueAtIndex(kern, i);
            if (CFGetTypeID(it) != CFDictionaryGetTypeID()) continue;
            CFDictionaryRef d = (CFDictionaryRef)it;
            char name[128] = {0};
            cstr_at(d, "Path", name, sizeof name);
            if (!name[0]) cstr_at(d, "BundlePath", name, sizeof name);
            if (!name[0]) continue;
            clean_field(name, tmp, sizeof tmp);
            badd(&b, "%s%s:%d", first ? "" : ",", tmp, bool_at(d, "Enabled", 0));
            first = 0;
        }
    }
    dprintf(fd, "OK %s\n", b.p);
    CFRelease(plist);
    return 1;
}

/* ------------------------------------------------------------------ */
/* 体检定义                                                            */
/* ------------------------------------------------------------------ */

typedef struct {
    const char *id;
    const char *title;
    const char *svc;
    const char *node;
    const char *fix;
    const char *level;   /* must / rec / opt / info */
} CheckDef;

static const CheckDef g_checks[] = {
    { "battery",  "电池与电量",   "AppleSmartBattery",       "BAT0",  "SMCBatteryManager.kext + SSDT-EC / SSDT-USBX", "must" },
    { "backlight","屏幕亮度",     "AppleBacklightDisplay",   "PNLF",  "SSDT-PNLF.aml + NootedRed 背光补丁",           "must" },
    { "gpu",      "核显加速",     "IOAccelerator",            "IGPU",  "NootedRed.kext（不要与 WhateverGreen 同装）",  "must" },
    { "audio",    "内置声卡",     "AppleHDAEngineOutput",     "HDEF",  "AppleALC.kext + boot-args alcid=<布局>",       "must" },
    { "wifi",     "无线网卡",     "AirportItlwm",             "WLAN",  "AirportItlwm-Sequoia.kext（按系统版本选）",    "must" },
    { "bt",       "蓝牙",         "IOBluetoothHCIController", "",      "IntelBluetoothFirmware + BlueToolFixup",       "rec"  },
    { "touchpad", "触控板",       "VoodooI2CHIDDevice",       "I2CD",  "VoodooI2C + VoodooI2CHID + VoodooGPIO",        "must" },
    { "keyboard", "键盘",         "ApplePS2Keyboard",         "KBD0",  "VoodooPS2Controller.kext",                     "must" },
    { "usb",      "USB 端口",     "IOUSBHostDevice",          "XHC0",  "USBMap.kext / USBToolBox",                     "must" },
    { "cpu",      "CPU 电源管理", "AppleACPICPU",             "CP00",  "SSDT-PLUG-ALT.aml",                            "must" },
    { "nvme",     "NVMe 硬盘",    "IONVMeController",         "NVME",  "NVMeFix.kext（可选）",                         "opt"  },
    { "sleep",    "睡眠与唤醒",   "IOPMrootDomain",           "PWRB",  "SSDT-GPRW + SSDT-PTSWAK；hibernatemode 0",     "rec"  },
    { "nvram",    "NVRAM",        "AppleEFINVRAM",            "",      "原生支持；清 NVRAM 后需重新注入",              "info" },
    { "sdcard",   "读卡器",       "AppleSDXCSlot",            "",      "通常无解，可忽略",                             "opt"  },
    { "fan",      "风扇转速",     "AppleSMC",                 "",      "SMCSuperIO（本机 SMC 未暴露转速）",            "info" },
    { "camera",   "摄像头",       "",                         "",      "USB 端口映射里保留摄像头端口",                  "info" },
};

/* ------------------------------------------------------------------ */
/* 主入口                                                              */
/* ------------------------------------------------------------------ */

int acpi_report(int fd)
{
    static char payload[48 * 1024];
    static char cfgpath[1024];
    Buf b;
    binit(&b, payload, sizeof payload);

    collect_nodes();
    collect_pci();

    int has_cfg = fpc_find_config(cfgpath, sizeof cfgpath);
    CFDictionaryRef root = NULL;
    char product[128] = "", bootargs[512] = "";
    int acpi_enabled = 0, acpi_total = 0, kext_enabled = 0, kext_total = 0;

    if (has_cfg) {
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault,
                        (const UInt8 *)cfgpath, (CFIndex)strlen(cfgpath), false);
        if (url) {
            CFReadStreamRef st = CFReadStreamCreateWithFile(kCFAllocatorDefault, url);
            if (st) {
                if (CFReadStreamOpen(st)) {
                    CFPropertyListRef pl = CFPropertyListCreateWithStream(kCFAllocatorDefault, st, 0,
                                            kCFPropertyListImmutable, NULL, NULL);
                    if (pl) {
                        if (CFGetTypeID(pl) == CFDictionaryGetTypeID()) root = (CFDictionaryRef)pl;
                        else CFRelease(pl);
                    }
                    CFReadStreamClose(st);
                }
                CFRelease(st);
            }
            CFRelease(url);
        }
    }

    CFDictionaryRef acpi = dict_at(root, "ACPI");
    CFArrayRef acpi_add = array_at(acpi, "Add");
    if (acpi_add) acpi_total = (int)CFArrayGetCount(acpi_add);
    for (CFIndex i = 0; acpi_add && i < CFArrayGetCount(acpi_add); i++) {
        CFTypeRef o = CFArrayGetValueAtIndex(acpi_add, i);
        if (o && CFGetTypeID(o) == CFDictionaryGetTypeID() && bool_at((CFDictionaryRef)o, "Enabled", 0))
            acpi_enabled++;
    }

    CFDictionaryRef kern = dict_at(root, "Kernel");
    CFArrayRef kern_add = array_at(kern, "Add");
    if (kern_add) kext_total = (int)CFArrayGetCount(kern_add);
    for (CFIndex i = 0; kern_add && i < CFArrayGetCount(kern_add); i++) {
        CFTypeRef o = CFArrayGetValueAtIndex(kern_add, i);
        if (o && CFGetTypeID(o) == CFDictionaryGetTypeID() && bool_at((CFDictionaryRef)o, "Enabled", 0))
            kext_enabled++;
    }

    CFDictionaryRef platform = dict_at(root, "PlatformInfo");
    CFDictionaryRef generic = dict_at(platform, "Generic");
    cstr_at(generic, "SystemProductName", product, sizeof product);

    CFDictionaryRef nvram = dict_at(root, "NVRAM");
    CFDictionaryRef nv_add = dict_at(nvram, "Add");
    CFTypeRef ba = val_at(nv_add, "7C436110-AB2A-4BBB-A880-FE41995C9F82");
    if (ba && CFGetTypeID(ba) == CFDictionaryGetTypeID()) {
        CFTypeRef bav = CFDictionaryGetValue((CFDictionaryRef)ba, CFSTR("boot-args"));
        if (bav) cfstr(bav, bootargs, sizeof bootargs);
    }

    char cfgsafe[1024], prodsafe[128], basafe[512];
    clean_field(cfgpath, cfgsafe, sizeof cfgsafe);
    clean_field(product, prodsafe, sizeof prodsafe);
    clean_field(bootargs, basafe, sizeof basafe);
    badd(&b, "CFG|%s|%s|%s|%d|%d|%d|%d|%d",
         cfgsafe, prodsafe, basafe, has_cfg ? 1 : 0,
         acpi_enabled, acpi_total, kext_enabled, kext_total);

    /* ---- ACPI 表 ---- */
    TableEnt tabs[128];
    int tn = 0;
    char acpidir[1200] = "";
    if (has_cfg) {
        snprintf(acpidir, sizeof acpidir, "%s", cfgpath);
        char *slash = strrchr(acpidir, '/');
        if (slash) { *slash = 0; snprintf(acpidir + strlen(acpidir), sizeof acpidir - strlen(acpidir), "/ACPI"); }
    }

    if (acpidir[0]) {
        DIR *d = opendir(acpidir);
        if (d) {
            struct dirent *e;
            while ((e = readdir(d)) && tn < (int)(sizeof tabs / sizeof tabs[0])) {
                size_t l = strlen(e->d_name);
                if (l < 4 || !str_ieq(e->d_name + l - 4, ".aml")) continue;
                char p[1400];
                snprintf(p, sizeof p, "%s/%s", acpidir, e->d_name);
                struct stat sb;
                memset(&tabs[tn], 0, sizeof tabs[tn]);
                snprintf(tabs[tn].name, sizeof tabs[tn].name, "%s", e->d_name);
                tabs[tn].size = stat(p, &sb) == 0 ? (long long)sb.st_size : 0;
                /* 在 config 的 Add 里找同名项 */
                for (CFIndex i = 0; acpi_add && i < CFArrayGetCount(acpi_add); i++) {
                    CFTypeRef o = CFArrayGetValueAtIndex(acpi_add, i);
                    if (!o || CFGetTypeID(o) != CFDictionaryGetTypeID()) continue;
                    char path[256] = "";
                    cstr_at((CFDictionaryRef)o, "Path", path, sizeof path);
                    if (str_ieq(path, e->d_name)) {
                        tabs[tn].in_cfg = 1;
                        tabs[tn].enabled = bool_at((CFDictionaryRef)o, "Enabled", 0);
                        break;
                    }
                }
                tn++;
            }
            closedir(d);
        }
    }

    /* config 里启用了但文件不在 ACPI 目录里 —— 这是会开不了机的错误 */
    for (CFIndex i = 0; acpi_add && i < CFArrayGetCount(acpi_add); i++) {
        CFTypeRef o = CFArrayGetValueAtIndex(acpi_add, i);
        if (!o || CFGetTypeID(o) != CFDictionaryGetTypeID()) continue;
        char path[256] = "";
        cstr_at((CFDictionaryRef)o, "Path", path, sizeof path);
        int found = 0;
        for (int k = 0; k < tn; k++) if (str_ieq(tabs[k].name, path)) { found = 1; break; }
        if (!found && tn < (int)(sizeof tabs / sizeof tabs[0])) {
            memset(&tabs[tn], 0, sizeof tabs[tn]);
            snprintf(tabs[tn].name, sizeof tabs[tn].name, "%s", path);
            tabs[tn].in_cfg = 1;
            tabs[tn].enabled = bool_at((CFDictionaryRef)o, "Enabled", 0);
            tabs[tn].missing = 1;
            tn++;
        }
    }
    qsort(tabs, (size_t)tn, sizeof tabs[0], table_cmp);

    badd(&b, "##");
    for (int i = 0; i < tn; i++) {
        char safe[160];
        clean_field(tabs[i].name, safe, sizeof safe);
        badd(&b, "%sT|%s|%d|%lld|%d|%d", i ? ";;" : "",
             safe, tabs[i].enabled, tabs[i].size, tabs[i].in_cfg, tabs[i].missing);
    }

    /* ---- 设备节点 ---- */
    /* 按名字排序，稳定输出 */
    for (int i = 0; i < g_node_n; i++)
        for (int k = i + 1; k < g_node_n; k++)
            if (strcmp(g_nodes[i].name, g_nodes[k].name) > 0) {
                NodeEnt t = g_nodes[i]; g_nodes[i] = g_nodes[k]; g_nodes[k] = t;
            }

    badd(&b, "##");
    static const char *keep_nodes[] = {
        "PCI0", "PLTF", "IGPU", "GFX0", "HDEF", "HDAU", "XHC0", "XHC1",
        "WLAN", "ARPT", "NVME", "LPC0", "RTC", "HPET", "EC", "EC0",
        "BAT0", "BAT1", "ADP1", "ACAD", "LID0", "PWRB", "SLPB",
        "PS2K", "PS2M", "KBD0", "I2CD", "GPIO", "TPM2", "PNLF",
        "BUS0", "SATA", "SAT1", "MCHC", "P010", "P020", "P080",
        "GP17", "GP18", "GPP4", "GPP6", "PSP", "MP2C", "MEM", "MEMR",
        NULL
    };
    int printed = 0;
    for (int k = 0; keep_nodes[k] && printed < 60; k++) {
        for (int i = 0; i < g_node_n; i++) {
            if (strcmp(g_nodes[i].name, keep_nodes[k]) != 0) continue;
            char hid[128] = "";
            node_prop(keep_nodes[k], hid, sizeof hid);
            char safe_hid[160];
            clean_field(hid, safe_hid, sizeof safe_hid);
            badd(&b, "%sN|%s|%s|%s", printed ? ";;" : "", keep_nodes[k], g_nodes[i].cls, safe_hid);
            printed++;
            break;
        }
    }

    /* ---- PCI 设备（Hackintool 思路）---- */
    badd(&b, "##");
    for (int i = 0; i < g_pci_n; i++) {
        PCIEnt *e = &g_pci[i];
        char safe[220];
        clean_field(e->path, safe, sizeof safe);
        badd(&b, "%sP|%s|%s|%04x:%04x|%s", i ? ";;" : "",
             e->name, e->ioname[0] ? e->ioname : "-",
             e->vendor, e->device, safe);
    }

    /* ---- 子系统体检 ---- */
    badd(&b, "##");
    int first = 1;
    for (size_t i = 0; i < sizeof g_checks / sizeof g_checks[0]; i++) {
        const CheckDef *c = &g_checks[i];
        int has_svc = svc_exists(c->svc);
        int has_node = c->node[0] ? node_exists(c->node) : 0;
        int status;
        if (strcmp(c->level, "info") == 0)
            status = (has_svc || has_node) ? 2 : 3;
        else if (strcmp(c->level, "opt") == 0)
            status = has_svc ? 2 : 3;
        else if (has_svc)
            status = 2;
        else if (has_node)
            status = 1;
        else
            status = 0;

        char detail[256];
        snprintf(detail, sizeof detail, "驱动 %s%s%s · 节点 %s%s",
                 c->svc[0] ? c->svc : "—", has_svc ? " 已加载" : " 未加载",
                 c->node[0] ? "" : "",
                 c->node[0] ? c->node : "—", (c->node[0] && !has_node) ? " 未出现" : "");
        if (i == 0 && has_svc) {
            /* 电池补一条实时容量，页面更像体检而不是静态清单 */
        }
        char safe_detail[300], safe_fix[300];
        clean_field(detail, safe_detail, sizeof safe_detail);
        clean_field(c->fix, safe_fix, sizeof safe_fix);
        badd(&b, "%sC|%s|%d|%s|%s|%s", first ? "" : ";;",
             c->id, status, safe_detail, safe_fix, c->level);
        first = 0;
    }

    if (root) CFRelease(root);

    /* 单行输出；GUI 按 ## / ;; / | 拆 */
    dprintf(fd, "OK %s\n", payload);
    return 1;
}
