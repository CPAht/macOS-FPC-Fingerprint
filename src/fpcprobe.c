/*
 * fpcprobe — FPC1022 (10a5:9200) 设备握手探针 for macOS
 *
 * 目标：验证 IOKit USB 通道 + 复现厂商 PSK 派生（HMAC-SHA256 校验 + AES-256-CBC 解密）
 * 协议参考：libfprint-fpc-disum / drivers/fpc1022
 *
 * 不依赖 libusb / OpenSSL：USB 走 IOKit，加密走 CommonCrypto
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

#include <CommonCrypto/CommonCrypto.h>

#define FPC_VID 0x10a5
#define FPC_PID 0x9200

#define CMD_INIT            0x01
#define CMD_ARM             0x02
#define CMD_ABORT           0x03
#define CMD_TLS_INIT        0x05
#define CMD_TLS_DATA        0x06
#define CMD_INDICATE_S_STATE 0x08
#define CMD_GET_IMG         0x09
#define CMD_GET_TLS_KEY     0x0B
#define CMD_FINGERPRINT_OFF 0x12
#define CMD_GET_STATE       0x50

#define EVT_HELLO           0x01
#define EVT_INIT_RESULT     0x02
#define EVT_ARM_RESULT      0x03
#define EVT_DEAD_PIXEL      0x04
#define EVT_TLS             0x05
#define EVT_FINGER_DOWN     0x06
#define EVT_FINGER_UP       0x07
#define EVT_IMAGE           0x08
#define EVT_USB_LOGS        0x09

#define TLS_KEY_MAGIC       0x0DEC0DED
#define TLS_PSK_SIZE        32
#define EVT_HDR_SIZE        12

static void hexdump(const char *tag, const unsigned char *p, size_t n)
{
    printf("%s (%zu bytes):\n", tag, n);
    for (size_t i = 0; i < n; i += 16) {
        printf("  %04zx  ", i);
        for (size_t j = 0; j < 16 && i + j < n; j++) printf("%02x ", p[i + j]);
        printf("\n");
    }
}

static uint32_t rd_le32(const unsigned char *p) { return p[0] | p[1]<<8 | p[2]<<16 | ((uint32_t)p[3])<<24; }
static uint32_t rd_be32(const unsigned char *p) { return ((uint32_t)p[0])<<24 | p[1]<<16 | p[2]<<8 | p[3]; }

/* ---------- 找设备 ---------- */

static io_service_t find_device(void)
{
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    if (!match) match = IOServiceMatching("IOUSBDevice");
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) != KERN_SUCCESS) return 0;

    io_service_t svc, found = 0;
    while ((svc = IOIteratorNext(iter))) {
        CFTypeRef v = IORegistryEntryCreateCFProperty(svc, CFSTR("idVendor"), kCFAllocatorDefault, 0);
        CFTypeRef p = IORegistryEntryCreateCFProperty(svc, CFSTR("idProduct"), kCFAllocatorDefault, 0);
        int vid = 0, pid = 0;
        if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberIntType, &vid);
        if (p && CFGetTypeID(p) == CFNumberGetTypeID()) CFNumberGetValue(p, kCFNumberIntType, &pid);
        if (v) CFRelease(v);
        if (p) CFRelease(p);

        if (vid == FPC_VID && pid == FPC_PID && !found) { found = svc; }
        else IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    return found;
}

/* ---------- 打开设备与接口 ---------- */

static IOUSBDeviceInterface **open_device(io_service_t svc)
{
    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID,
                                          kIOCFPlugInInterfaceID, &plug, &score) != KERN_SUCCESS) {
        fprintf(stderr, "IOCreatePlugInInterfaceForService 失败\n");
        return NULL;
    }
    IOUSBDeviceInterface **dev = NULL;
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&dev);
    (*plug)->Release(plug);
    if (!dev) { fprintf(stderr, "QueryInterface(device) 失败\n"); return NULL; }

    IOReturn r = (*dev)->USBDeviceOpen(dev);
    if (r != kIOReturnSuccess) {
        fprintf(stderr, "USBDeviceOpen 失败: 0x%08x\n", r);
        (*dev)->Release(dev);
        return NULL;
    }
    return dev;
}

static IOUSBInterfaceInterface **open_interface(IOUSBDeviceInterface **dev, UInt8 *pipe_in)
{
    io_iterator_t iter = 0;
    IOUSBFindInterfaceRequest ireq;
    ireq.bInterfaceClass    = kIOUSBFindInterfaceDontCare;
    ireq.bInterfaceSubClass = kIOUSBFindInterfaceDontCare;
    ireq.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    ireq.bAlternateSetting  = kIOUSBFindInterfaceDontCare;
    if ((*dev)->CreateInterfaceIterator(dev, &ireq, &iter) != kIOReturnSuccess) {
        fprintf(stderr, "CreateInterfaceIterator 失败\n");
        return NULL;
    }

    IOUSBInterfaceInterface **result = NULL;
    io_service_t ifsvc;
    while ((ifsvc = IOIteratorNext(iter))) {
        IOCFPlugInInterface **plug = NULL;
        SInt32 score = 0;
        if (IOCreatePlugInInterfaceForService(ifsvc, kIOUSBInterfaceUserClientTypeID,
                                              kIOCFPlugInInterfaceID, &plug, &score) != KERN_SUCCESS) {
            IOObjectRelease(ifsvc);
            continue;
        }
        IOUSBInterfaceInterface **intf = NULL;
        (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID), (LPVOID *)&intf);
        (*plug)->Release(plug);
        IOObjectRelease(ifsvc);
        if (!intf) continue;

        IOReturn r = (*intf)->USBInterfaceOpen(intf);
        if (r != kIOReturnSuccess) {
            fprintf(stderr, "USBInterfaceOpen 失败: 0x%08x\n", r);
            (*intf)->Release(intf);
            continue;
        }

        /* 从接口描述符里找 bulk IN 端点，拿到 pipeRef */
        UInt8 numEndpoints = 0;
        (*intf)->GetNumEndpoints(intf, &numEndpoints);
        printf("[接口] 端点数 = %u\n", numEndpoints);

        UInt8 found_pipe = 0;
        for (UInt8 pr = 1; pr <= numEndpoints; pr++) {
            UInt8 dir = 0, num = 0, tt = 0, interval = 0;
            UInt16 mps = 0;
            if ((*intf)->GetPipeProperties(intf, pr, &dir, &num, &tt, &mps, &interval) == kIOReturnSuccess) {
                printf("[接口] pipe %u: dir=%s ep=0x%02x type=%s mps=%u\n",
                       pr, dir ? "IN" : "OUT", num,
                       tt == kUSBBulk ? "bulk" : (tt == kUSBInterrupt ? "interrupt" : "control"),
                       mps);
                if (tt == kUSBBulk && dir == kUSBIn && num == 2) found_pipe = pr;
            }
        }
        if (!found_pipe) { (*intf)->USBInterfaceClose(intf); (*intf)->Release(intf); continue; }

        *pipe_in = found_pipe;
        result = intf;
        break;
    }
    IOObjectRelease(iter);
    return result;
}

/* ---------- 传输封装 ---------- */

static IOReturn ctrl_out(IOUSBInterfaceInterface **intf, UInt8 req, UInt16 val,
                         UInt16 idx, const void *data, UInt16 len)
{
    IOUSBDevRequest r;
    memset(&r, 0, sizeof(r));
    r.bmRequestType = 0x40;             /* host->device, vendor, device */
    r.bRequest = req;
    r.wValue = val;
    r.wIndex = idx;
    r.wLength = len;
    r.pData = (void *)data;
    return (*intf)->ControlRequest(intf, 0, &r);
}

static IOReturn ctrl_in(IOUSBInterfaceInterface **intf, UInt8 req, UInt16 val, UInt16 idx,
                        void *buf, UInt16 len, UInt16 *done)
{
    IOUSBDevRequest r;
    memset(&r, 0, sizeof(r));
    r.bmRequestType = 0xC0;             /* device->host, vendor, device */
    r.bRequest = req;
    r.wValue = val;
    r.wIndex = idx;
    r.wLength = len;
    r.pData = buf;
    IOReturn rc = (*intf)->ControlRequest(intf, 0, &r);
    if (done) *done = r.wLenDone;
    return rc;
}

/* ---------- 主流程 ---------- */

static int decrypt_psk(const unsigned char *pkt, size_t pkt_len, unsigned char *psk, size_t *psk_len)
{
    if (pkt_len < 28) { fprintf(stderr, "TLS key 包太短: %zu\n", pkt_len); return -1; }

    uint32_t magic = rd_le32(pkt);
    uint32_t key_off = rd_le32(pkt + 4), key_len = rd_le32(pkt + 8);
    uint32_t aad_off = rd_le32(pkt + 12), aad_len = rd_le32(pkt + 16);
    uint32_t sig_off = rd_le32(pkt + 20), sig_len = rd_le32(pkt + 24);

    printf("[TLS-KEY] magic=0x%08x key=%u+%u aad=%u+%u sig=%u+%u\n",
           magic, key_off, key_len, aad_off, aad_len, sig_off, sig_len);

    if (magic != TLS_KEY_MAGIC) { fprintf(stderr, "magic 不匹配\n"); return -1; }
    if (aad_off > pkt_len || aad_len > pkt_len - aad_off) { fprintf(stderr, "aad 越界\n"); return -1; }
    if (key_off > pkt_len || key_len > pkt_len - key_off) { fprintf(stderr, "key 越界\n"); return -1; }
    if (sig_off > pkt_len || sig_len > pkt_len - sig_off) { fprintf(stderr, "sig 越界\n"); return -1; }

    const char *aad_expect = "FPC TLS Keys";
    if (aad_len != 13 || memcmp(pkt + aad_off, aad_expect, 13) != 0) {
        fprintf(stderr, "AAD 不匹配（期望 \"FPC TLS Keys\"）\n");
        return -1;
    }
    printf("[TLS-KEY] AAD 匹配 OK\n");

    /* HMAC key = SHA256("FPC_HMAC_KEY") —— 13 字节含结尾 NUL */
    unsigned char hmac_key[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256("FPC_HMAC_KEY", 13, hmac_key);

    unsigned char computed[CC_SHA256_DIGEST_LENGTH];
    CCHmacContext hctx;
    CCHmacInit(&hctx, kCCHmacAlgSHA256, hmac_key, sizeof(hmac_key));
    CCHmacUpdate(&hctx, pkt + aad_off, aad_len);
    CCHmacUpdate(&hctx, pkt + key_off, key_len);
    CCHmacFinal(&hctx, computed);

    printf("[TLS-KEY] HMAC 计算: ");
    for (int i = 0; i < 32; i++) printf("%02x", computed[i]);
    printf("\n[TLS-KEY] HMAC 设备: ");
    for (uint32_t i = 0; i < sig_len; i++) printf("%02x", pkt[sig_off + i]);
    printf("\n");

    if (sig_len != 32 || memcmp(computed, pkt + sig_off, 32) != 0) {
        fprintf(stderr, "!! HMAC 校验失败\n");
        return -1;
    }
    printf("[TLS-KEY] HMAC 校验通过\n");

    /* sealing key = SHA256("FPC_SEALING_KEY") —— 16 字节含 NUL */
    unsigned char seal_key[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256("FPC_SEALING_KEY", 16, seal_key);

    unsigned char iv[16];
    memset(iv, 0, sizeof(iv));   /* 零 IV */
    size_t outmoved = 0;
    unsigned char plain[512];
    CCCryptorStatus cs = CCCrypt(kCCDecrypt, kCCAlgorithmAES, 0 /* 无填充 */,
                                 seal_key, kCCKeySizeAES256, iv,
                                 pkt + key_off, key_len,
                                 plain, sizeof(plain), &outmoved);
    if (cs != kCCSuccess) { fprintf(stderr, "AES 解密失败: %d\n", cs); return -1; }

    memcpy(psk, plain, outmoved);
    *psk_len = outmoved;
    printf("[TLS-KEY] PSK 解密成功，长度 = %zu\n", outmoved);
    hexdump("[TLS-KEY] PSK", psk, outmoved);
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);

    printf("=== FPC1022 探针 ===\n");
    io_service_t svc = find_device();
    if (!svc) { fprintf(stderr, "未找到 10a5:9200 设备\n"); return 1; }
    printf("[1] 找到设备\n");

    IOUSBDeviceInterface **dev = open_device(svc);
    IOObjectRelease(svc);
    if (!dev) return 1;
    printf("[2] 设备已打开\n");

    /* 当前配置 */
    UInt8 cfg = 0;
    if ((*dev)->GetConfiguration(dev, &cfg) == kIOReturnSuccess) printf("[2] 当前配置 = %u\n", cfg);

    IOUSBConfigurationDescriptorPtr cd = NULL;
    if ((*dev)->GetConfigurationDescriptorPtr(dev, 0, &cd) == kIOReturnSuccess && cd) {
        printf("[2] 配置描述符: 接口数 = %u, 总长 = %u\n", cd->bNumInterfaces, cd->wTotalLength);
    }

    if (cfg == 0) {
        IOReturn r = (*dev)->SetConfiguration(dev, 1);
        printf("[2] SetConfiguration(1) -> 0x%08x\n", r);
        usleep(300000);
    }

    UInt8 pipe_in = 0;
    IOUSBInterfaceInterface **intf = open_interface(dev, &pipe_in);
    if (!intf) { fprintf(stderr, "接口打开失败\n"); return 1; }
    printf("[3] 接口已打开，bulk IN pipeRef = %u\n", pipe_in);

    /* --- INDICATE_S_STATE (S0) --- */
    IOReturn r = ctrl_out(intf, CMD_INDICATE_S_STATE, 0x0010, 0, NULL, 0);
    printf("[4] INDICATE_S_STATE(0x08) -> 0x%08x\n", r);
    usleep(200000);

    /* --- GET_STATE --- */
    unsigned char state[72];
    UInt16 done = 0;
    memset(state, 0, sizeof(state));
    r = ctrl_in(intf, CMD_GET_STATE, 0, 0, state, sizeof(state), &done);
    printf("[5] GET_STATE(0x50) -> 0x%08x, 收到 %u 字节\n", r, done);
    if (r == kIOReturnSuccess && done) hexdump("[5] state", state, done < 32 ? done : 32);

    /* --- INIT --- */
    unsigned char init_data[4] = { 0x10, 0x2f, 0x11, 0x17 };
    r = ctrl_out(intf, CMD_INIT, 0x0001, 0, init_data, 4);
    printf("[6] INIT(0x01) -> 0x%08x\n", r);

    /* 读事件，等 INIT_RESULT */
    unsigned char buf[2048];
    for (int i = 0; i < 20; i++) {
        UInt32 size = sizeof(buf);
        IOReturn rr = (*intf)->ReadPipeTO(intf, pipe_in, buf, &size, 1000, 3000);
        if (rr != kIOReturnSuccess) { printf("[7] 读事件失败 0x%08x\n", rr); usleep(200000); continue; }
        if (size < EVT_HDR_SIZE) continue;
        uint32_t code = rd_be32(buf);
        uint32_t len  = rd_be32(buf + 4);
        printf("[7] 事件 code=0x%02x len=%u (收到 %u)\n", code, len, size);
        if (code == EVT_INIT_RESULT) break;
    }

    /* --- GET_TLS_KEY --- */
    unsigned char keypkt[1000];
    memset(keypkt, 0, sizeof(keypkt));
    r = ctrl_in(intf, CMD_GET_TLS_KEY, 0, 0, keypkt, sizeof(keypkt), &done);
    printf("[8] GET_TLS_KEY(0x0B) -> 0x%08x, 收到 %u 字节\n", r, done);
    if (r != kIOReturnSuccess || done < 28) {
        fprintf(stderr, "取密钥包失败\n");
        printf("\n=== 结论：USB 通道 OK，但密钥包读取失败 ===\n");
        (*intf)->USBInterfaceClose(intf); (*intf)->Release(intf);
        (*dev)->USBDeviceClose(dev); (*dev)->Release(dev);
        return 2;
    }

    unsigned char psk[64];
    size_t psk_len = 0;
    int rc = decrypt_psk(keypkt, done, psk, &psk_len);

    /* ---- 可选：抓 ClientHello ---- */
    if (argc > 1 && strcmp(argv[1], "tls") == 0) {
        printf("\n[9] 发送 TLS_INIT(0x05)\n");
        r = ctrl_out(intf, CMD_TLS_INIT, 0x0001, 0, NULL, 0);
        printf("[9] TLS_INIT -> 0x%08x\n", r);

        for (int i = 0; i < 12; i++) {
            UInt32 size = sizeof(buf);
            IOReturn rr = (*intf)->ReadPipeTO(intf, pipe_in, buf, &size, 2000, 4000);
            if (rr != kIOReturnSuccess) { printf("[9] 读失败 0x%08x\n", rr); continue; }
            if (size < EVT_HDR_SIZE) continue;
            uint32_t code = rd_be32(buf);
            uint32_t len  = rd_be32(buf + 4);
            printf("[9] 事件 code=0x%02x len=%u size=%u\n", code, len, size);
            if (code != EVT_TLS) continue;

            /* TLS record 从事件头之后开始 */
            const unsigned char *rec = buf + EVT_HDR_SIZE;
            size_t rec_len = size - EVT_HDR_SIZE;
            if (rec_len < 5) continue;
            printf("[9] TLS record: type=%u ver=%02x%02x len=%u\n",
                   rec[0], rec[1], rec[2], (rec[3] << 8) | rec[4]);

            const unsigned char *hs = rec + 5;
            size_t hs_len = rec_len - 5;
            if (hs_len < 4) continue;
            printf("[9] handshake type=%u len=%u\n", hs[0],
                   (hs[1] << 16) | (hs[2] << 8) | hs[3]);
            if (hs[0] != 1) {                       /* 只要 ClientHello */
                if (hs[0] == 2) break;              /* ServerHello -> 说明角色反了 */
                continue;
            }

            size_t p = 4;
            unsigned ver = (hs[p] << 8) | hs[p + 1]; p += 2;
            printf("[9] client_version = 0x%04x\n", ver);
            printf("[9] client_random  = ");
            for (int k = 0; k < 32; k++) printf("%02x", hs[p + k]);
            printf("\n");
            p += 32;

            unsigned sid_len = hs[p++];
            printf("[9] session_id_len = %u\n", sid_len);
            p += sid_len;

            unsigned cs_len = (hs[p] << 8) | hs[p + 1]; p += 2;
            printf("[9] 客户端提供 %u 个密码套件:\n", cs_len / 2);
            for (unsigned k = 0; k + 1 < cs_len; k += 2) {
                unsigned cs = (hs[p + k] << 8) | hs[p + k + 1];
                printf("      0x%04x", cs);
                if (cs == 0x00AE) printf("  <- PSK-AES128-CBC-SHA256 (纯 PSK)");
                if (cs == 0x00AF) printf("  <- PSK-AES256-CBC-SHA384");
                if (cs == 0x008C) printf("  <- PSK-AES128-CBC-SHA");
                if (cs == 0xC035) printf("  <- ECDHE-PSK-AES128-CBC-SHA256");
                if (cs == 0xC036) printf("  <- ECDHE-PSK-AES256-CBC-SHA384");
                if (cs == 0xC037) printf("  <- ECDHE-PSK-AES128-CBC-SHA");
                if (cs == 0x00A8) printf("  <- PSK-AES128-GCM-SHA256");
                if (cs == 0x00A9) printf("  <- PSK-AES256-GCM-SHA384");
                printf("\n");
            }
            break;
        }
    }

    printf("\n");
    if (rc == 0) {
        printf("=== 结论：PSK 派生成功，协议链路验证通过 ===\n");
    } else {
        printf("=== 结论：USB OK，PSK 派生失败（见上方原因）===\n");
    }

    (*intf)->USBInterfaceClose(intf);
    (*intf)->Release(intf);
    (*dev)->USBDeviceClose(dev);
    (*dev)->Release(dev);
    return rc;
}
