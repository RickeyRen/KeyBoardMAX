"""Unicorn 测试 patch_fnnotify.py。usage: emu_fnnotify.py fnnotify.raw [stock-or-modesrc.raw 对照]"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
STOP = 0x1000100
KEYSTATE, MODE, USBCFG, PEND, RPT = 0x20510, 0x20338, 0x20022, 0x20038, 0x20043
DISPATCH = 0x10129AA          # 键位动作分发：r0 = 动作（4 字节小端），r1 = 是否按下
FN = 0x0000010A               # FN 键的键位项 0A 01 00 00
KEY_A = 0x00040000            # 普通键 A：00 00 04 00


def mk(img, mode=4, usb=1, state=0):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000)
    mu.mem_write(MODE, bytes([mode])); mu.mem_write(USBCFG, bytes([usb]))
    mu.mem_write(KEYSTATE, bytes([state]))
    return mu


def call(mu, fn, r0=0, r1=0):
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R0, r0), (UC_ARM_REG_R1, r1), (UC_ARM_REG_R4, 0x4444),
                 (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(fn | 1, STOP, count=20000)
    return (mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and mu.reg_read(UC_ARM_REG_R4) == 0x4444 and
            mu.reg_read(UC_ARM_REG_R5) == 0x5555 and mu.reg_read(UC_ARM_REG_R6) == 0x6666 and
            mu.reg_read(UC_ARM_REG_R7) == 0x7777)


fails = 0
def check(name, got, want):
    global fails
    if got != want: fails += 1
    print(f"{'OK ' if got == want else 'BAD'} {name}: got {got} want {want}")

rb = lambda mu, a, n=1: bytes(mu.mem_read(a, n))
img = open(sys.argv[1], 'rb').read()

# 有线：按下 → [05 3B 01 00] 排队，FN 状态位置 1；松开 → [05 3B 00 00]，状态位清 0
mu = mk(img)
ok = call(mu, DISPATCH, FN, 1)
check('wired press', (rb(mu, RPT, 4).hex(), rb(mu, PEND)[0] & 8, rb(mu, KEYSTATE)[0] & 2, ok), ('053b0100', 8, 2, True))
mu.mem_write(RPT, bytes(4)); mu.mem_write(PEND, b'\0')
ok = call(mu, DISPATCH, FN, 1)
check('repeat press: no new report', (rb(mu, RPT, 4).hex(), rb(mu, PEND)[0] & 8, rb(mu, KEYSTATE)[0] & 2, ok), ('00000000', 0, 2, True))
ok = call(mu, DISPATCH, FN, 0)
check('wired release', (rb(mu, RPT, 4).hex(), rb(mu, PEND)[0] & 8, rb(mu, KEYSTATE)[0] & 2, ok), ('053b0000', 8, 0, True))
# 其他位不受影响
mu = mk(img, state=0xF5)
call(mu, DISPATCH, FN, 1)
check('other bits kept on press', rb(mu, KEYSTATE)[0], 0xF7)
call(mu, DISPATCH, FN, 0)
check('other bits kept on release', rb(mu, KEYSTATE)[0], 0xF5)
# 2.4G（模式 0，接收器已连接 0x200BD=4）也发；蓝牙（模式 1–3）不发，但 FN 照常生效
mu = mk(img, mode=0); mu.mem_write(0x200BD, b'\x04')
call(mu, DISPATCH, FN, 1)
check('2.4G press', rb(mu, RPT, 4).hex(), '053b0100')
mu = mk(img, mode=2)
call(mu, DISPATCH, FN, 1)
check('BT press: no report, fn still works', (rb(mu, RPT, 4).hex(), rb(mu, KEYSTATE)[0] & 2), ('00000000', 2))
# USB 没枚举好时不发
mu = mk(img, usb=0)
call(mu, DISPATCH, FN, 1)
check('wired not configured: no report', rb(mu, RPT, 4).hex(), '00000000')
# 普通键不触发通知
mu = mk(img)
ok = call(mu, DISPATCH, KEY_A, 1)
check('normal key: no report', (rb(mu, RPT, 4).hex(), ok), ('00000000', True))

# 对照：原固件按 FN 不发通知
if len(sys.argv) > 2:
    ref = open(sys.argv[2], 'rb').read()
    mu = mk(ref)
    call(mu, DISPATCH, FN, 1)
    check('reference firmware: no report', (rb(mu, RPT, 4).hex(), rb(mu, KEYSTATE)[0] & 2), ('00000000', 2))
print('FAILS', fails); sys.exit(1 if fails else 0)
