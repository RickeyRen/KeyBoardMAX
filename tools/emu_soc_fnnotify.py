"""Unicorn 测试 patch_soc_fnnotify.py。usage: emu_soc_fnnotify.py fnnotify.raw [不带补丁的对照镜像]"""
import sys
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
STOP = 0x1000100
KEYSTATE, MODE, USBCFG, LINK24, PEND, RPT = 0x20F00, 0x20B10, 0x204CC, 0x203A8, 0x203E0, 0x203F6
DISPATCH = 0x1018E36          # 键位动作分发：r0 = 动作（4 字节小端），r1 = 是否按下
FN = 0x0000010A               # FN 键的键位项 0A 01 00 00
KEY_A = 0x00040000            # 普通键 A：00 00 04 00


def mk(img, mode=6, usb=2, state=0, link=0):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(MODE, bytes([mode])); mu.mem_write(USBCFG, bytes([usb]))
    mu.mem_write(LINK24, bytes([link])); mu.mem_write(KEYSTATE, bytes([state]))
    return mu


def call(mu, fn, r0=0, r1=0):
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    regs = (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)
    for r, v in zip(regs, (0x4444, 0x5555, 0x6666, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_R0, r0); mu.reg_write(UC_ARM_REG_R1, r1)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(fn | 1, STOP, count=20000)
    return mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and [mu.reg_read(r) for r in regs] == [0x4444, 0x5555, 0x6666, 0x7777]


fails = 0
def check(name, got, want):
    global fails
    if got != want: fails += 1
    print(f"{'OK ' if got == want else 'BAD'} {name}: got {got} want {want}")

rb = lambda mu, a, n=1: bytes(mu.mem_read(a, n))
img = open(sys.argv[1], 'rb').read()

# 有线：按下 → [05 3B 01 00] 排队，FN 状态位置 1；按住重复调用不再发；松开 → [05 3B 00 00]，状态位清 0
mu = mk(img)
ok = call(mu, DISPATCH, FN, 1)
check('wired press', (rb(mu, RPT, 4).hex(), rb(mu, PEND)[0] & 8, rb(mu, KEYSTATE)[0] & 2, ok), ('053b0100', 8, 2, True))
mu.mem_write(RPT, bytes(4)); mu.mem_write(PEND, b'\0')
ok = call(mu, DISPATCH, FN, 1)
check('repeat press: no new report', (rb(mu, RPT, 4).hex(), rb(mu, PEND)[0] & 8, rb(mu, KEYSTATE)[0] & 2, ok), ('00000000', 0, 2, True))
ok = call(mu, DISPATCH, FN, 0)
check('wired release', (rb(mu, RPT, 4).hex(), rb(mu, PEND)[0] & 8, rb(mu, KEYSTATE)[0] & 2, ok), ('053b0000', 8, 0, True))
mu.mem_write(RPT, bytes(4)); mu.mem_write(PEND, b'\0')
call(mu, DISPATCH, FN, 0)
check('repeat release: no new report', rb(mu, RPT, 4).hex(), '00000000')
# 其他位、待发送标志的其他位不受影响
mu = mk(img, state=0xF5); mu.mem_write(PEND, b'\x41')
call(mu, DISPATCH, FN, 1)
check('other bits kept on press', (rb(mu, KEYSTATE)[0], rb(mu, PEND)[0]), (0xF7, 0x49))
call(mu, DISPATCH, FN, 0)
check('other bits kept on release', rb(mu, KEYSTATE)[0], 0xF5)
# 2.4G（模式 5，接收器已连上 0x203A8 = 4）也发；蓝牙（模式 0–4）不发，但 FN 照常生效
mu = mk(img, mode=5, link=4)
call(mu, DISPATCH, FN, 1)
check('2.4G press', rb(mu, RPT, 4).hex(), '053b0100')
mu = mk(img, mode=1)
call(mu, DISPATCH, FN, 1)
check('BT press: no report, fn still works', (rb(mu, RPT, 4).hex(), rb(mu, KEYSTATE)[0] & 2), ('00000000', 2))
# USB 没配置好时不发
mu = mk(img, usb=0)
call(mu, DISPATCH, FN, 1)
check('wired not configured: no report, fn still works', (rb(mu, RPT, 4).hex(), rb(mu, KEYSTATE)[0] & 2), ('00000000', 2))
# 普通键不触发通知
mu = mk(img)
ok = call(mu, DISPATCH, KEY_A, 1)
check('normal key: no report', (rb(mu, RPT, 4).hex(), ok), ('00000000', True))

# 对照：原固件按 FN 不发通知，状态位一样
if len(sys.argv) > 2:
    ref = open(sys.argv[2], 'rb').read()
    for p in (1, 0):
        a, b = mk(ref, state=0xF5 if p == 0 else 0xF1), mk(img, state=0xF5 if p == 0 else 0xF1)
        call(a, DISPATCH, FN, p); call(b, DISPATCH, FN, p)
        check(f'stock pressed={p}: no report', rb(a, RPT, 4).hex(), '00000000')
        check(f'same FN state as stock pressed={p}', rb(b, KEYSTATE), rb(a, KEYSTATE))

print('FAILS', fails)
sys.exit(1 if fails else 0)
