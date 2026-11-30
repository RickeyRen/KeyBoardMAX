"""在 v410 上加救砖入口：开机时按住 Esc 就进升级模式。usage: patch_backdoor.py stock.raw out.raw"""
import sys, struct
B = 0x1000200
SCAN, ENTER_BOOT, TIMER_START = 0x1011D24, 0x1018C24, 0x1010444
CALL_SITE = 0x10104FA          # main 里原来的 bl TIMER_START
HOOK = 0x101F600               # 文件 0x1F400，主程序后面的全零区
RAW_COL0 = 0x2055A             # 扫键后第 0 列的原始读值，bit=0 表示按下，bit0 = 第 0 行 = Esc

def bl(at, target):
    off = target - (at + 4)
    assert -(1 << 24) <= off < (1 << 24) and off % 2 == 0
    s = 1 if off < 0 else 0
    i1, i2 = (off >> 23) & 1, (off >> 22) & 1
    j1, j2 = (~i1 ^ s) & 1, (~i2 ^ s) & 1
    hw1 = 0xF000 | (s << 10) | ((off >> 12) & 0x3FF)
    hw2 = 0xD000 | (j1 << 13) | (j2 << 11) | ((off >> 1) & 0x7FF)
    return struct.pack('<HH', hw1, hw2)

def hook():
    c = bytearray()
    h = lambda v: c.extend(struct.pack('<H', v))
    h(0xB510)                          # +0  push {r4, lr}
    c += bl(HOOK + 2, SCAN)            # +2  bl scan
    c += bl(HOOK + 6, SCAN)            # +6  bl scan（扫两次，第二次的读值更可靠）
    h(0x4805)                          # +10 ldr r0, [pc, #20]  -> +32
    h(0x7800)                          # +12 ldrb r0, [r0]
    h(0x2101)                          # +14 movs r1, #1
    h(0x4208)                          # +16 tst r0, r1
    h(0xD101)                          # +18 bne +24（Esc 没按）
    c += bl(HOOK + 20, ENTER_BOOT)     # +20 bl enter_boot（写升级标志并复位，不会返回）
    c += bl(HOOK + 24, TIMER_START)    # +24 bl 原来的定时器启动
    h(0xBD10)                          # +28 pop {r4, pc}
    h(0xBF00)                          # +30 nop
    c += struct.pack('<I', RAW_COL0)   # +32 字面量
    return bytes(c)

def main():
    img = bytearray(open(sys.argv[1], 'rb').read())
    site = CALL_SITE - B
    assert img[site:site + 4] == bl(CALL_SITE, TIMER_START), "call site mismatch"
    code = hook()
    off = HOOK - B
    assert all(b == 0 for b in img[off:off + 0x100]), "cave not empty"
    img[off:off + len(code)] = code
    img[site:site + 4] = bl(CALL_SITE, HOOK)
    open(sys.argv[2], 'wb').write(img)
    print("hook", len(code), "bytes at", hex(HOOK))

if __name__ == '__main__':
    main()
