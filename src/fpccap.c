/*
 * fpccap — FPC1022 (10a5:9200) 指纹图像采集 for macOS
 *
 * 完整链路：IOKit USB -> INIT -> PSK 派生 -> TLS1.2-PSK 握手 -> ARM -> 取图
 * 零第三方依赖：USB 用 IOKit，加密用 CommonCrypto
 *
 * 用法: ./fpccap out.pgm [timeout_seconds]
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <sys/time.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <CommonCrypto/CommonCrypto.h>

#define FPC_VID 0x10a5
#define FPC_PID 0x9200

#define CMD_INIT             0x01
#define CMD_ARM              0x02
#define CMD_ABORT            0x03
#define CMD_TLS_INIT         0x05
#define CMD_TLS_DATA         0x06
#define CMD_INDICATE_S_STATE 0x08
#define CMD_GET_IMG          0x09
#define CMD_GET_TLS_KEY      0x0B
#define CMD_FINGERPRINT_OFF  0x12
#define CMD_GET_STATE        0x50

#define EVT_INIT_RESULT 0x02
#define EVT_TLS         0x05
#define EVT_FINGER_DOWN 0x06
#define EVT_FINGER_UP   0x07
#define EVT_IMAGE       0x08

#define TLS_KEY_MAGIC   0x0DEC0DED
#define EVT_HDR_SIZE    12
#define TLS_MSG_HDR     24
#define IMG_W 112
#define IMG_H 88
#define IMG_SIZE (IMG_W * IMG_H)

#define CS_PSK_AES128_CBC_SHA256 0x00AE
#define MAC_LEN 32
#define ENC_LEN 16

static int g_verbose = 0;
static int g_loop = 0;   /* 常驻模式：永不退出，每轮重新布防 */
#define LOG(...) do { if (g_verbose) printf(__VA_ARGS__); } while (0)

static uint32_t rd_le32(const unsigned char *p){return p[0]|p[1]<<8|p[2]<<16|((uint32_t)p[3])<<24;}
static uint32_t rd_be32(const unsigned char *p){return ((uint32_t)p[0])<<24|p[1]<<16|p[2]<<8|p[3];}
static void wr_be16(unsigned char *p,unsigned v){p[0]=v>>8;p[1]=v;}
static void wr_be32(unsigned char *p,uint32_t v){p[0]=v>>24;p[1]=v>>16;p[2]=v>>8;p[3]=v;}

static void hexdump(const char *tag, const unsigned char *p, size_t n)
{
    printf("%s (%zu): ", tag, n);
    for (size_t i = 0; i < n && i < 48; i++) printf("%02x", p[i]);
    if (n > 48) printf("...");
    printf("\n");
}

/* ================= 加密原语（CommonCrypto） ================= */

static void sha256(const void *d, size_t n, unsigned char *out){CC_SHA256(d,(CC_LONG)n,out);}
static void hmac_sha256(const void *k,size_t kn,const void *d,size_t dn,unsigned char *out){
    CCHmacContext c; CCHmacInit(&c,kCCHmacAlgSHA256,k,kn); CCHmacUpdate(&c,d,dn); CCHmacFinal(&c,out);
}

/* TLS 1.2 PRF = P_SHA256 */
static void tls_prf(const unsigned char *secret, size_t slen,
                    const char *label, const unsigned char *seed, size_t seedlen,
                    unsigned char *out, size_t outlen)
{
    size_t ll = strlen(label);
    unsigned char *ls = malloc(ll + seedlen);
    memcpy(ls, label, ll);
    if (seedlen) memcpy(ls + ll, seed, seedlen);
    size_t lsl = ll + seedlen;

    unsigned char A[32], tmp[32];
    hmac_sha256(secret, slen, ls, lsl, A);          /* A(1) */

    size_t done = 0;
    while (done < outlen) {
        CCHmacContext c;
        CCHmacInit(&c, kCCHmacAlgSHA256, secret, slen);
        CCHmacUpdate(&c, A, 32);
        CCHmacUpdate(&c, ls, lsl);
        CCHmacFinal(&c, tmp);
        size_t n = outlen - done < 32 ? outlen - done : 32;
        memcpy(out + done, tmp, n);
        done += n;
        hmac_sha256(secret, slen, A, 32, A);        /* A(i+1) */
    }
    free(ls);
}

/* ================= USB 层 ================= */

typedef struct {
    IOUSBDeviceInterface    **dev;
    IOUSBInterfaceInterface **intf;
    UInt8 pipe_in;
    unsigned char evbuf[8192];
    size_t evlen;
    size_t evexp;
} usb_t;

static io_service_t find_device(void)
{
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice");
    if (!m) m = IOServiceMatching("IOUSBDevice");
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, m, &it) != KERN_SUCCESS) return 0;
    io_service_t s, found = 0;
    while ((s = IOIteratorNext(it))) {
        CFTypeRef v = IORegistryEntryCreateCFProperty(s, CFSTR("idVendor"), kCFAllocatorDefault, 0);
        CFTypeRef p = IORegistryEntryCreateCFProperty(s, CFSTR("idProduct"), kCFAllocatorDefault, 0);
        int vid = 0, pid = 0;
        if (v && CFGetTypeID(v)==CFNumberGetTypeID()) CFNumberGetValue(v,kCFNumberIntType,&vid);
        if (p && CFGetTypeID(p)==CFNumberGetTypeID()) CFNumberGetValue(p,kCFNumberIntType,&pid);
        if (v) CFRelease(v);
        if (p) CFRelease(p);
        if (vid==FPC_VID && pid==FPC_PID && !found) found = s; else IOObjectRelease(s);
    }
    IOObjectRelease(it);
    return found;
}

static int usb_open(usb_t *u)
{
    memset(u, 0, sizeof(*u));
    io_service_t svc = find_device();
    if (!svc) { fprintf(stderr, "找不到指纹设备 10a5:9200\n"); return -1; }

    IOCFPlugInInterface **plug = NULL; SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID,
                                          kIOCFPlugInInterfaceID, &plug, &score) != KERN_SUCCESS) {
        IOObjectRelease(svc); return -1;
    }
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID*)&u->dev);
    (*plug)->Release(plug);
    IOObjectRelease(svc);
    if (!u->dev) return -1;

    if ((*u->dev)->USBDeviceOpen(u->dev) != kIOReturnSuccess) {
        fprintf(stderr, "USBDeviceOpen 失败（可能需要 root 或设备被占用）\n");
        return -1;
    }

    UInt8 cfg = 0;
    (*u->dev)->GetConfiguration(u->dev, &cfg);
    if (cfg == 0) { (*u->dev)->SetConfiguration(u->dev, 1); usleep(300000); }

    io_iterator_t it = 0;
    IOUSBFindInterfaceRequest req;
    req.bInterfaceClass = req.bInterfaceSubClass = req.bInterfaceProtocol = req.bAlternateSetting = kIOUSBFindInterfaceDontCare;
    if ((*u->dev)->CreateInterfaceIterator(u->dev, &req, &it) != kIOReturnSuccess) return -1;

    io_service_t is; 
    while ((is = IOIteratorNext(it))) {
        IOCFPlugInInterface **ip = NULL; SInt32 sc = 0;
        if (IOCreatePlugInInterfaceForService(is, kIOUSBInterfaceUserClientTypeID,
                                              kIOCFPlugInInterfaceID, &ip, &sc) != KERN_SUCCESS) {
            IOObjectRelease(is); continue;
        }
        IOUSBInterfaceInterface **intf = NULL;
        (*ip)->QueryInterface(ip, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID), (LPVOID*)&intf);
        (*ip)->Release(ip);
        IOObjectRelease(is);
        if (!intf) continue;
        if ((*intf)->USBInterfaceOpen(intf) != kIOReturnSuccess) { (*intf)->Release(intf); continue; }

        UInt8 nep = 0; UInt8 pipe = 0;
        (*intf)->GetNumEndpoints(intf, &nep);
        for (UInt8 pr = 1; pr <= nep; pr++) {
            UInt8 dir=0,num=0,tt=0,iv=0; UInt16 mps=0;
            if ((*intf)->GetPipeProperties(intf,pr,&dir,&num,&tt,&mps,&iv)==kIOReturnSuccess)
                if (tt==kUSBBulk && dir==kUSBIn && num==2) pipe = pr;
        }
        if (!pipe) { (*intf)->USBInterfaceClose(intf); (*intf)->Release(intf); continue; }
        u->intf = intf; u->pipe_in = pipe;
        break;
    }
    IOObjectRelease(it);
    if (!u->intf) { fprintf(stderr, "找不到 bulk IN 0x82 接口\n"); return -1; }
    return 0;
}

static void usb_close(usb_t *u)
{
    if (u->intf) { (*u->intf)->USBInterfaceClose(u->intf); (*u->intf)->Release(u->intf); }
    if (u->dev)  { (*u->dev)->USBDeviceClose(u->dev);     (*u->dev)->Release(u->dev); }
    memset(u, 0, sizeof(*u));
}

static IOReturn ctrl_out(usb_t *u, UInt8 req, UInt16 val, UInt16 idx, const void *data, UInt16 len)
{
    IOUSBDevRequest r; memset(&r,0,sizeof(r));
    r.bmRequestType=0x40; r.bRequest=req; r.wValue=val; r.wIndex=idx;
    r.wLength=len; r.pData=(void*)data;
    return (*u->intf)->ControlRequest(u->intf, 0, &r);
}

static IOReturn ctrl_in(usb_t *u, UInt8 req, UInt16 val, UInt16 idx, void *buf, UInt16 len, UInt16 *done)
{
    IOUSBDevRequest r; memset(&r,0,sizeof(r));
    r.bmRequestType=0xC0; r.bRequest=req; r.wValue=val; r.wIndex=idx;
    r.wLength=len; r.pData=buf;
    IOReturn rc = (*u->intf)->ControlRequest(u->intf, 0, &r);
    if (done) *done = r.wLenDone;
    return rc;
}

/* 读一个完整事件；返回 0 成功，payload 指到 evbuf+12，plen 为负载长度 */
static int usb_read_event(usb_t *u, uint32_t *code, unsigned char **payload, size_t *plen, int timeout_ms)
{
    for (;;) {
        if (u->evexp == 0 && u->evlen >= EVT_HDR_SIZE) {
            uint32_t l = rd_be32(u->evbuf + 4);
            if (l < EVT_HDR_SIZE || l > sizeof(u->evbuf)) { u->evlen = 0; return -1; }
            u->evexp = l;
        }
        if (u->evexp && u->evlen >= u->evexp) {
            *code = rd_be32(u->evbuf);
            *payload = u->evbuf + EVT_HDR_SIZE;
            *plen = u->evexp - EVT_HDR_SIZE;
            return 0;
        }
        unsigned char tmp[4096];
        UInt32 size = sizeof(tmp);
        IOReturn rr = (*u->intf)->ReadPipeTO(u->intf, u->pipe_in, tmp, &size, 0, timeout_ms);
        if (rr != kIOReturnSuccess) return -1;
        if (size == 0) continue;
        if (u->evlen + size > sizeof(u->evbuf)) { u->evlen = 0; u->evexp = 0; continue; }
        memcpy(u->evbuf + u->evlen, tmp, size);
        u->evlen += size;
    }
}

static void usb_consume_event(usb_t *u)
{
    if (!u->evexp) return;
    size_t rem = u->evlen - u->evexp;
    memmove(u->evbuf, u->evbuf + u->evexp, rem);
    u->evlen = rem;
    u->evexp = 0;
}

/* ================= TLS 1.2-PSK（服务端） ================= */

typedef struct {
    usb_t *usb;
    unsigned char master[48];
    unsigned char cmac[MAC_LEN], smac[MAC_LEN];
    unsigned char ckey[ENC_LEN], skey[ENC_LEN];
    uint64_t rseq, wseq;
    int encrypted_r, encrypted_w;
    unsigned char *raw; size_t rawlen, rawcap; /* 尚未解析的 TLS 记录字节流 */
    unsigned char *in;  size_t inlen, incap;   /* 解出的 TLS 明文流 */
    unsigned char *hs;  size_t hslen, hscap;   /* 握手消息转录 */
} tls_t;

static void buf_append(unsigned char **buf, size_t *len, size_t *cap, const void *d, size_t n)
{
    if (*len + n > *cap) {
        *cap = (*len + n) * 2 + 512;
        *buf = realloc(*buf, *cap);
    }
    memcpy(*buf + *len, d, n);
    *len += n;
}

/* 发一条 TLS 记录（经 CMD_TLS_DATA 控制传输） */
static int tls_send_record(tls_t *t, unsigned char type, const unsigned char *payload, size_t n)
{
    unsigned char rec[5 + 4096 + 64 + 32];
    if (n > 4096) return -1;
    size_t off = 5;

    if (t->encrypted_w) {
        unsigned char mac[32], hdr[13];
        wr_be32(hdr, 0); wr_be32(hdr + 4, (uint32_t)t->wseq);
        hdr[8] = type; hdr[9] = 0x03; hdr[10] = 0x03;
        wr_be16(hdr + 11, (uint16_t)n);
        CCHmacContext c;
        CCHmacInit(&c, kCCHmacAlgSHA256, t->smac, MAC_LEN);
        CCHmacUpdate(&c, hdr, 13);
        CCHmacUpdate(&c, payload, n);
        CCHmacFinal(&c, mac);
        t->wseq++;

        size_t fraghdr = n + 32;
        unsigned pad = 16 - (fraghdr % 16);
        unsigned char plain[4096 + 32 + 256];
        memcpy(plain, payload, n);
        memcpy(plain + n, mac, 32);
        memset(plain + fraghdr, pad - 1, pad);
        size_t plainlen = fraghdr + pad;

        unsigned char iv[16];
        arc4random_buf(iv, 16);
        memcpy(rec + off, iv, 16); off += 16;

        size_t moved = 0;
        CCCryptorStatus cs = CCCrypt(kCCEncrypt, kCCAlgorithmAES, 0,
                                     t->skey, ENC_LEN, iv,
                                     plain, plainlen, rec + off, sizeof(plain) + 32, &moved);
        if (cs != kCCSuccess) { fprintf(stderr, "AES 加密失败\n"); return -1; }
        off += moved;
    } else {
        memcpy(rec + off, payload, n); off += n;
    }

    rec[0] = type; rec[1] = 0x03; rec[2] = 0x03;
    wr_be16(rec + 3, (uint16_t)(off - 5));

    /* 分片经控制传输下发 */
    size_t sent = 0;
    while (sent < off) {
        size_t chunk = off - sent > 2048 ? 2048 : off - sent;
        IOReturn r = ctrl_out(t->usb, CMD_TLS_DATA, 0x0001, 0, rec + sent, (UInt16)chunk);
        if (r != kIOReturnSuccess) { fprintf(stderr, "TLS_DATA 下发失败 0x%08x\n", r); return -1; }
        sent += chunk;
    }
    LOG("  -> TLS record type=%u len=%zu\n", type, off - 5);
    return 0;
}

/* 把收到的原始 TLS 字节追加进记录流 */
static void tls_feed_raw(tls_t *t, const unsigned char *d, size_t n)
{
    buf_append(&t->raw, &t->rawlen, &t->rawcap, d, n);
}

/* 逐条解析记录：CCS 与加密记录可能合并、也可能拆分 */
static void tls_process_raw(tls_t *t)
{
    while (t->rawlen >= 5) {
        unsigned type = t->raw[0];
        size_t rlen = (t->raw[3] << 8) | t->raw[4];
        if (rlen > 8192) { t->rawlen = 0; return; }
        if (t->rawlen < 5 + rlen) return;               /* 不完整，等更多 */

        const unsigned char *p = t->raw + 5;

        if (type == 20) {                               /* ChangeCipherSpec 恒为明文 */
            t->encrypted_r = 1;
            LOG("  <- ChangeCipherSpec\n");
        } else if (!t->encrypted_r) {
            buf_append(&t->in, &t->inlen, &t->incap, p, rlen);
        } else {
            if (rlen < 16 + 32 + 1) {
                fprintf(stderr, "警告: 加密记录过短 %zu\n", rlen);
            } else {
                unsigned char iv[16];
                memcpy(iv, p, 16);
                unsigned char plain[8192];
                size_t moved = 0;
                CCCryptorStatus cs = CCCrypt(kCCDecrypt, kCCAlgorithmAES, 0,
                                             t->ckey, ENC_LEN, iv, p + 16, rlen - 16,
                                             plain, sizeof(plain), &moved);
                if (cs != kCCSuccess) {
                    fprintf(stderr, "AES 解密失败\n");
                } else {
                    unsigned pad = plain[moved - 1] + 1;
                    if (pad <= moved && moved - pad >= 32) {
                        size_t content = moved - pad - 32;
                        unsigned char hdr[13];
                        wr_be32(hdr, 0); wr_be32(hdr + 4, (uint32_t)t->rseq);
                        hdr[8] = (unsigned char)type; hdr[9] = 0x03; hdr[10] = 0x03;
                        wr_be16(hdr + 11, (uint16_t)content);
                        unsigned char mac[32];
                        CCHmacContext c;
                        CCHmacInit(&c, kCCHmacAlgSHA256, t->cmac, MAC_LEN);
                        CCHmacUpdate(&c, hdr, 13);
                        CCHmacUpdate(&c, plain, content);
                        CCHmacFinal(&c, mac);
                        t->rseq++;
                        if (memcmp(mac, plain + content, 32) != 0)
                            fprintf(stderr, "警告: 记录 MAC 不匹配\n");
                        buf_append(&t->in, &t->inlen, &t->incap, plain, content);
                    } else {
                        fprintf(stderr, "警告: 填充非法\n");
                    }
                }
            }
        }

        size_t used = 5 + rlen;
        memmove(t->raw, t->raw + used, t->rawlen - used);
        t->rawlen -= used;
    }
}

/* 阻塞直到明文流里至少有 need 字节 */
static int tls_wait(tls_t *t, size_t need, int timeout_ms)
{
    struct timeval t0; gettimeofday(&t0, NULL);
    while (t->inlen < need) {
        uint32_t code; unsigned char *p; size_t plen;
        if (usb_read_event(t->usb, &code, &p, &plen, 400) == 0) {
            if (code == EVT_TLS && plen) tls_feed_raw(t, p, plen);
            usb_consume_event(t->usb);
            tls_process_raw(t);
        }
        struct timeval t1; gettimeofday(&t1, NULL);
        long ms = (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_usec - t0.tv_usec) / 1000;
        if (ms > timeout_ms) return -1;
    }
    return 0;
}

static void tls_consume(tls_t *t, size_t n)
{
    if (n >= t->inlen) { t->inlen = 0; return; }
    memmove(t->in, t->in + n, t->inlen - n);
    t->inlen -= n;
}

/* 读一次 USB 事件并推动 TLS 状态机。返回 0=无事发生 1=已处理 2=收到原始 FINGER_DOWN */
static int tls_pump(tls_t *t, int timeout_ms)
{
    uint32_t code; unsigned char *p; size_t plen;
    if (usb_read_event(t->usb, &code, &p, &plen, timeout_ms) != 0) return 0;
    if (g_verbose >= 2) fprintf(stderr, "  [evt] code=0x%02x len=%zu\n", code, plen);
    int ret = 1;
    if (code == EVT_TLS && plen) {
        tls_feed_raw(t, p, plen);
        tls_process_raw(t);
    } else if (code == EVT_FINGER_DOWN) {
        ret = 2;
    }
    usb_consume_event(t->usb);
    return ret;
}

/* 握手：我们做服务端，PSK 由设备密封密钥派生 */
static int tls_handshake(tls_t *t, const unsigned char *psk, size_t psklen)
{
    /* 1. 等 ClientHello */
    if (tls_wait(t, 4, 5000) != 0) { fprintf(stderr, "等 ClientHello 超时\n"); return -1; }
    size_t ch_len = 4 + ((t->in[1] << 16) | (t->in[2] << 8) | t->in[3]);
    if (tls_wait(t, ch_len, 5000) != 0) { fprintf(stderr, "ClientHello 不完整\n"); return -1; }

    unsigned char *ch = malloc(ch_len);
    memcpy(ch, t->in, ch_len);
    tls_consume(t, ch_len);
    buf_append(&t->hs, &t->hslen, &t->hscap, ch, ch_len);

    if (ch[0] != 1) { fprintf(stderr, "不是 ClientHello (type=%u)\n", ch[0]); return -1; }
    unsigned char client_random[32];
    memcpy(client_random, ch + 6, 32);      /* 4 + ver2 + random32 */
    LOG("  ClientHello: ver=%02x%02x suites_len=%u\n", ch[4], ch[5],
        (ch[4+2+32+1+ch[4+2+32]] << 8) | ch[4+2+32+1+ch[4+2+32]+1]);

    /* 2. ServerHello */
    unsigned char server_random[32];
    struct timeval tv; gettimeofday(&tv, NULL);
    for (int i = 0; i < 32; i++) server_random[i] = (unsigned char)(arc4random() & 0xff);
    if (server_random[0] & 0x80) { /* 保留 */ }

    unsigned char sh[2 + 32 + 1 + 2 + 1];
    size_t shl = 0;
    sh[shl++] = 0x03; sh[shl++] = 0x03;
    memcpy(sh + shl, server_random, 32); shl += 32;
    sh[shl++] = 0;                                  /* session_id */
    wr_be16(sh + shl, CS_PSK_AES128_CBC_SHA256); shl += 2;
    sh[shl++] = 0;                                  /* null compression */

    unsigned char msg[1 + 3 + 64];
    msg[0] = 2; wr_be32(msg + 1, 0); msg[1] = 0; msg[2] = 0; msg[3] = (unsigned char)shl;
    memcpy(msg + 4, sh, shl);
    buf_append(&t->hs, &t->hslen, &t->hscap, msg, 4 + shl);
    if (tls_send_record(t, 22, msg, 4 + shl) != 0) return -1;

    /* 3. ServerHelloDone */
    unsigned char shd[4] = { 14, 0, 0, 0 };
    buf_append(&t->hs, &t->hslen, &t->hscap, shd, 4);
    if (tls_send_record(t, 22, shd, 4) != 0) return -1;

    /* 4. 等 ClientKeyExchange */
    if (tls_wait(t, 4, 5000) != 0) { fprintf(stderr, "等 ClientKeyExchange 超时\n"); return -1; }
    size_t cke_len = 4 + ((t->in[1] << 16) | (t->in[2] << 8) | t->in[3]);
    if (tls_wait(t, cke_len, 5000) != 0) return -1;
    unsigned char *cke = malloc(cke_len);
    memcpy(cke, t->in, cke_len);
    tls_consume(t, cke_len);
    buf_append(&t->hs, &t->hslen, &t->hscap, cke, cke_len);
    LOG("  ClientKeyExchange type=%u len=%zu\n", cke[0], cke_len);

    /* 5. 派生密钥：premaster = u16(psklen) || 零串(psklen) || u16(psklen) || psk  (RFC 4279) */
    unsigned char premaster[2 + 64 + 2 + 64];
    size_t pml = 0;
    premaster[pml++] = (unsigned char)(psklen >> 8);
    premaster[pml++] = (unsigned char)(psklen & 0xff);
    memset(premaster + pml, 0, psklen); pml += psklen;
    premaster[pml++] = (unsigned char)(psklen >> 8);
    premaster[pml++] = (unsigned char)(psklen & 0xff);
    memcpy(premaster + pml, psk, psklen); pml += psklen;

    unsigned char seed[64];
    memcpy(seed, client_random, 32);
    memcpy(seed + 32, server_random, 32);
    tls_prf(premaster, pml, "master secret", seed, 64, t->master, 48);

    unsigned char kb[96];
    memcpy(seed, server_random, 32);
    memcpy(seed + 32, client_random, 32);
    tls_prf(t->master, 48, "key expansion", seed, 64, kb, sizeof(kb));
    memcpy(t->cmac, kb, 32);
    memcpy(t->smac, kb + 32, 32);
    memcpy(t->ckey, kb + 64, 16);
    memcpy(t->skey, kb + 80, 16);
    LOG("  master secret 派生完成\n");

    /* 6-7. 等 ChangeCipherSpec + 加密的 client Finished */
    if (tls_wait(t, 16, 8000) != 0) {
        fprintf(stderr, "等 client Finished 超时（明文流仅 %zu 字节）\n", t->inlen);
        return -1;
    }
    if (t->in[0] != 20) {
        fprintf(stderr, "期望 Finished(type=20)，实际 type=%u\n", t->in[0]);
        return -1;
    }
    unsigned char th[32];
    sha256(t->hs, t->hslen, th);
    unsigned char expect[12];
    tls_prf(t->master, 48, "client finished", th, 32, expect, 12);
    if (memcmp(expect, t->in + 4, 12) != 0) {
        fprintf(stderr, "client Finished 校验失败\n");
        hexdump("  expect", expect, 12);
        hexdump("  got   ", t->in + 4, 12);
        return -1;
    }
    LOG("  client Finished 校验通过\n");

    /* client Finished 计入转录，随后才能算 server Finished */
    buf_append(&t->hs, &t->hslen, &t->hscap, t->in, 16);
    tls_consume(t, 16);

    /* 8. 发 server ChangeCipherSpec + Finished */
    unsigned char ccs = 1;
    if (tls_send_record(t, 20, &ccs, 1) != 0) return -1;
    t->encrypted_w = 1;

    sha256(t->hs, t->hslen, th);
    unsigned char sfin[12];
    tls_prf(t->master, 48, "server finished", th, 32, sfin, 12);

    unsigned char cf[16];
    cf[0] = 20; cf[1] = 0; cf[2] = 0; cf[3] = 12;
    memcpy(cf + 4, sfin, 12);
    if (tls_send_record(t, 22, cf, 16) != 0) return -1;

    LOG("  TLS 握手完成\n");
    free(ch); free(cke);
    return 0;
}

/* ================= 主流程 ================= */

static int derive_psk(usb_t *u, unsigned char *psk, size_t *psklen)
{
    unsigned char pkt[1000]; UInt16 done = 0;
    if (ctrl_in(u, CMD_GET_TLS_KEY, 0, 0, pkt, sizeof(pkt), &done) != kIOReturnSuccess) return -1;
    if (done < 28) return -1;

    uint32_t magic = rd_le32(pkt);
    uint32_t ko = rd_le32(pkt+4), kl = rd_le32(pkt+8);
    uint32_t ao = rd_le32(pkt+12), al = rd_le32(pkt+16);
    uint32_t so = rd_le32(pkt+20), sl = rd_le32(pkt+24);
    if (magic != TLS_KEY_MAGIC) return -1;
    if (ao + al > done || ko + kl > done || so + sl > done) return -1;
    if (al != 13 || memcmp(pkt + ao, "FPC TLS Keys", 13) != 0) return -1;

    unsigned char hk[32], sig[32];
    sha256("FPC_HMAC_KEY", 13, hk);
    CCHmacContext c;
    CCHmacInit(&c, kCCHmacAlgSHA256, hk, 32);
    CCHmacUpdate(&c, pkt + ao, al);
    CCHmacUpdate(&c, pkt + ko, kl);
    CCHmacFinal(&c, sig);
    if (sl != 32 || memcmp(sig, pkt + so, 32) != 0) return -1;

    unsigned char sk[32], iv[16];
    sha256("FPC_SEALING_KEY", 16, sk);
    memset(iv, 0, 16);
    size_t moved = 0;
    if (CCCrypt(kCCDecrypt, kCCAlgorithmAES, 0, sk, 32, iv, pkt + ko, kl,
                psk, 128, &moved) != kCCSuccess) return -1;
    *psklen = moved;
    return 0;
}

static int device_init(usb_t *u)
{
    ctrl_out(u, CMD_INDICATE_S_STATE, 0x0010, 0, NULL, 0);
    usleep(150000);

    unsigned char st[72]; UInt16 d = 0;
    ctrl_in(u, CMD_GET_STATE, 0, 0, st, sizeof(st), &d);

    unsigned char init_data[4] = { 0x10, 0x2f, 0x11, 0x17 };
    if (ctrl_out(u, CMD_INIT, 0x0001, 0, init_data, 4) != kIOReturnSuccess) return -1;

    for (int i = 0; i < 20; i++) {
        uint32_t code; unsigned char *p; size_t plen;
        if (usb_read_event(u, &code, &p, &plen, 2000) == 0) {
            LOG("  事件 0x%02x len=%zu\n", code, plen);
            usb_consume_event(u);
            if (code == EVT_INIT_RESULT) return 0;
        }
    }
    return -1;
}

/* 一轮完整流程：布防 -> 等手指 -> 取图 -> 存盘
 * 返回  0 成功
 *      -1 等待手指超时（可从新布防继续）
 *      -2 设备/协议错误（调用方应重建会话）
 */
static int capture_round(usb_t *u, tls_t *t, const char *outpath, int timeout_s)
{
    /* ARM 流程：stop -> abort -> session_off -> start */
    unsigned char stop_data[4] = { 0x12, 0x2f, 0x11, 0x17 };
    ctrl_out(u, CMD_ARM, 0x0001, 0, stop_data, 4);
    usleep(80000);
    ctrl_out(u, CMD_ABORT, 1, 0, NULL, 0);
    usleep(80000);
    ctrl_out(u, CMD_FINGERPRINT_OFF, 0, 0, NULL, 0);
    usleep(80000);

    /* 手指还压在传感器上时 ARM 会失败，这不是设备坏了，重试即可 */
    unsigned char arm_data[4] = { 0x11, 0x2f, 0x11, 0x17 };
    int armed = 0;
    for (int attempt = 0; attempt < 6 && !armed; attempt++) {
        if (ctrl_out(u, CMD_ARM, 0x0001, 0, arm_data, 4) == kIOReturnSuccess) { armed = 1; break; }
        fprintf(stderr, "ARM 第 %d 次失败，300ms 后重试\n", attempt + 1);
        usleep(300000);
    }
    if (!armed) { fprintf(stderr, "ARM 连续失败，判定设备异常\n"); return -2; }
    printf("[5] 已布防，等待手指（%d 秒超时）...\n", timeout_s);

    /* 等 FINGER_DOWN（内层消息或原始事件均可） */
    time_t start = time(NULL);
    int finger = 0;
    while (!finger && (time(NULL) - start) < timeout_s) {
        int r = tls_pump(t, 500);
        if (r == 2) { finger = 1; printf("[6] 检测到手指（原始事件）\n"); break; }
        while (t->inlen >= 8) {
            uint32_t cmdid = rd_be32(t->in);
            uint32_t total = rd_be32(t->in + 4);
            if (total < 8 || total > 20000) { tls_consume(t, t->inlen); break; }
            if (t->inlen < total) break;
            LOG("  内层消息 cmdid=%u len=%u\n", cmdid, total);
            if (cmdid == EVT_FINGER_DOWN) { finger = 1; printf("[6] 检测到手指\n"); }
            tls_consume(t, total);
            if (finger) break;
        }
    }
    if (!finger) return -1;

    /* 取图 */
    usleep(120000);
    ctrl_out(u, CMD_GET_IMG, 0x0000, 0, NULL, 0);

    unsigned char img[IMG_W * IMG_H];
    int got = 0;
    start = time(NULL);
    while (!got && (time(NULL) - start) < 10) {
        tls_pump(t, 500);
        while (t->inlen >= 8) {
            uint32_t cmdid = rd_be32(t->in);
            uint32_t total = rd_be32(t->in + 4);
            if (total < 8 || total > 20000) { tls_consume(t, t->inlen); break; }
            if (t->inlen < total) break;
            LOG("  内层消息 cmdid=%u len=%u\n", cmdid, total);
            if (cmdid == EVT_IMAGE) {
                if (total == TLS_MSG_HDR + IMG_SIZE) {
                    memcpy(img, t->in + TLS_MSG_HDR, IMG_SIZE);
                    got = 1;
                    printf("[7] 收到图像 112x88\n");
                } else {
                    fprintf(stderr, "图像长度异常: %u\n", total);
                }
            }
            tls_consume(t, total);
            if (got) break;
        }
    }
    if (!got) { fprintf(stderr, "取图失败\n"); return -2; }

    FILE *f = fopen(outpath, "wb");
    if (!f) { perror("写文件"); return -2; }
    fprintf(f, "P5\n%d %d\n255\n", IMG_W, IMG_H);
    fwrite(img, 1, IMG_SIZE, f);
    fclose(f);
    printf("[8] 已保存 %s\n", outpath);

    unsigned mn = 255, mx = 0; unsigned long sum = 0;
    for (int i = 0; i < IMG_SIZE; i++) { if (img[i] < mn) mn = img[i]; if (img[i] > mx) mx = img[i]; sum += img[i]; }
    printf("[8] 灰度范围 %u-%u 均值 %lu（范围应明显大于 20）\n", mn, mx, sum / IMG_SIZE);
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc < 2) { fprintf(stderr, "用法: %s out.pgm [timeout_sec] [-v]\n", argv[0]); return 1; }
    const char *outpath = argv[1];
    int timeout_s = argc > 2 ? atoi(argv[2]) : 20;
    g_verbose = (argc > 3 && strcmp(argv[3], "-v") == 0);
    for (int ai = 3; ai < argc; ai++) {
        if (strcmp(argv[ai], "--loop") == 0) g_loop = 1;
        if (strcmp(argv[ai], "-v") == 0) g_verbose = 1;
    }
    /* 全局起点：握手、布防、等待手指共用同一份时间预算，
       否则锁屏等场景握手偏慢时总耗时会被撑爆，被守护进程强杀 */
    time_t T0 = time(NULL);

    usb_t u;
    if (usb_open(&u) != 0) return 1;
    printf("[1] 设备已打开 (pipe %u)\n", u.pipe_in);

    if (device_init(&u) != 0) { fprintf(stderr, "设备初始化失败\n"); usb_close(&u); return 1; }
    printf("[2] INIT 完成\n");

    unsigned char psk[64]; size_t psklen = 0;
    if (derive_psk(&u, psk, &psklen) != 0) { fprintf(stderr, "PSK 派生失败\n"); usb_close(&u); return 1; }
    printf("[3] PSK 派生完成 (%zu 字节)\n", psklen);

    /* TLS 握手 */
    if (ctrl_out(&u, CMD_TLS_INIT, 0x0001, 0, NULL, 0) != kIOReturnSuccess) {
        fprintf(stderr, "TLS_INIT 失败\n"); usb_close(&u); return 1;
    }

    tls_t t; memset(&t, 0, sizeof(t));
    t.usb = &u;
    if (tls_handshake(&t, psk, psklen) != 0) { fprintf(stderr, "TLS 握手失败\n"); usb_close(&u); return 1; }
    printf("[4] TLS 握手成功\n");

    /* 单次模式：抓一张就走（CLI 调试用） */
    if (!g_loop) {
        int rc2 = capture_round(&u, &t, outpath, timeout_s);
        usb_close(&u);
        if (rc2 == -1) { fprintf(stderr, "等待手指超时\n"); return 1; }
        if (rc2 != 0) { fprintf(stderr, "取图失败\n"); return 1; }
        return 0;
    }

    /* 常驻模式：设备保持打开、会话保持存活，每轮重新布防。
       锁屏下只有"锁屏前就已布防"的会话才能收到手指事件，所以必须常驻。 */
    printf("[LOOP] 常驻布防启动，输出 %s\n", outpath);
    int soft = 0;
    for (;;) {
        int rc2 = capture_round(&u, &t, outpath, timeout_s);
        if (rc2 == -2) {
            /* 手指压在传感器上时 ARM 会失败，这是正常情况，不能当成设备坏了：
             * 一旦退出就得重开 USB，还会丢掉"锁屏前已布防"的会话。
             * 先软重试；连续多轮都不行才交给守护进程重启。 */
            soft++;
            if (soft >= 6) {
                fprintf(stderr, "[LOOP] 连续 %d 轮布防失败，退出等待守护进程重启\n", soft);
                usb_close(&u);
                return 3;
            }
            fprintf(stderr, "[LOOP] 本轮布防失败（手指可能还压着），500ms 后重试 %d/6\n", soft);
            usleep(500000);
            continue;
        }
        if (rc2 == 0) {
            soft = 0;
            printf("CAPTURED %s\n", outpath);
            usleep(400000);   /* 同一按次不要连拍两帧 */
        }
    }
}
