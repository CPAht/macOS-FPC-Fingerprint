/*
 * hidprobe.c — 探测能否创建虚拟 HID 键盘
 *
 * macOS 的锁屏密码框启用了 secure input，CGEvent 注入会被丢弃；
 * 但 IOHIDUserDevice 创建的是 HID 层设备，理论上不受此限制。
 * 本程序只做一件事：尝试创建，不发送任何按键。
 */
#include <IOKit/hidsystem/IOHIDUserDevice.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <mach/mach_time.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <unistd.h>

/* 标准 Boot Keyboard 报告描述符 */
static const uint8_t kbd_desc[] = {
    0x05, 0x01,        /* Usage Page (Generic Desktop) */
    0x09, 0x06,        /* Usage (Keyboard) */
    0xA1, 0x01,        /* Collection (Application) */
    0x05, 0x07,        /*   Usage Page (Keyboard) */
    0x19, 0xE0,        /*   Usage Min (224) */
    0x29, 0xE7,        /*   Usage Max (231) */
    0x15, 0x00,        /*   Logical Min (0) */
    0x25, 0x01,        /*   Logical Max (1) */
    0x75, 0x01,        /*   Report Size (1) */
    0x95, 0x08,        /*   Report Count (8) */
    0x81, 0x02,        /*   Input (Data,Var,Abs) 修饰键 */
    0x95, 0x01,        /*   Report Count (1) */
    0x75, 0x08,        /*   Report Size (8) */
    0x81, 0x01,        /*   Input (Const) 保留 */
    0x95, 0x05,        /*   Report Count (5) */
    0x75, 0x01,        /*   Report Size (1) */
    0x05, 0x08,        /*   Usage Page (LED) */
    0x19, 0x01,        /*   Usage Min (1) */
    0x29, 0x05,        /*   Usage Max (5) */
    0x91, 0x02,        /*   Output (Data,Var,Abs) */
    0x95, 0x01,        /*   Report Count (1) */
    0x75, 0x03,        /*   Report Size (3) */
    0x91, 0x01,        /*   Output (Const) */
    0x95, 0x06,        /*   Report Count (6) */
    0x75, 0x08,        /*   Report Size (8) */
    0x15, 0x00,        /*   Logical Min (0) */
    0x25, 0x65,        /*   Logical Max (101) */
    0x05, 0x07,        /*   Usage Page (Keyboard) */
    0x19, 0x00,        /*   Usage Min (0) */
    0x29, 0x65,        /*   Usage Max (101) */
    0x81, 0x00,        /*   Input (Data,Array) 6 个按键 */
    0xC0
};

int main(void)
{
    CFDataRef desc = CFDataCreate(kCFAllocatorDefault, kbd_desc, sizeof kbd_desc);
    if (!desc) { printf("FAIL: CFDataCreate\n"); return 1; }

    CFMutableDictionaryRef props = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(props, CFSTR(kIOHIDReportDescriptorKey), desc);

    IOHIDUserDeviceRef dev = IOHIDUserDeviceCreateWithProperties(kCFAllocatorDefault, props, 0);
    if (!dev) {
        printf("FAIL: IOHIDUserDeviceCreate 返回 NULL（可能缺少权限/entitlement）\n");
        return 2;
    }
    printf("OK: 虚拟 HID 键盘创建成功\n");

    /* 再试一次发送能力：用 0 报告（全松键），不产生任何字符 */
    uint8_t zero[8] = { 0 };
    IOReturn r = IOHIDUserDeviceHandleReportWithTimeStamp(dev, mach_absolute_time(), zero, sizeof zero);
    printf("HandleReport(zero) = 0x%x %s\n", r, r == kIOReturnSuccess ? "成功" : "失败");

    printf("uid=%d euid=%d\n", (int)getuid(), (int)geteuid());
    return 0;
}
