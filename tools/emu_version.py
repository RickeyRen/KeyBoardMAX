"""Unicorn 测试 patch_version.py：0x3A 应答第 12 字节是版本号，其余应答内容和不带版本号的镜像一样。
usage: emu_version.py old|soc versioned.raw base.raw VERSION"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *

B, STOP = 0x1000200, 0x1000100
board, new, base, ver = sys.argv[1], open(sys.argv[2], 'rb').read(), open(sys.argv[3], 'rb').read(), int(sys.argv[4])
if board == 'old':
    BUF, DISPATCH, FLASH_SIZE = 0x20F64, 0x101940E, 0x40000
else:
    BUF, DISPATCH, FLASH_SIZE = 0x21ADC, 0x10226A6, 0x50000


def mk(image):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, FLASH_SIZE); mu.mem_write(B, image)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(0xF873C, struct.pack('<H', 0xFFEF))
    if board == 'old':
        mu.mem_write(0x200EC, b'\x01' + bytes(19))
        mu.hook_add(UC_HOOK_CODE, lambda uc, a, s, u: uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1) if a == 0x1011FD6 else None)
    return mu


def cmd(image, body):
    mu = mk(image)
    pkt = bytearray(64); pkt[:len(body)] = body; pkt[4] = 0xEE
    pkt[8:12] = b'\xee' * 4
    pkt[7] = (0xFF - sum(pkt[:7])) & 0xFF
    mu.mem_write(BUF, bytes(pkt))
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(DISPATCH | 1, STOP, count=50000)
    ok = (mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and
          [mu.reg_read(r) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)] == [0x4444, 0x5555, 0x6666, 0x7777])
    return bytes(mu.mem_read(BUF, 16)), ok


fails = 0
def check(name, got, want):
    global fails
    if got != want: fails += 1
    print(f"{'OK ' if got == want else 'BAD'} [{board}] {name}: got {got} want {want}")

a, ok_a = cmd(new, [0x3A, 0]); b, ok_b = cmd(base, [0x3A, 0])
check('0x3A reply [12] = version', (a[12], ok_a), (ver, True))
check('0x3A reply otherwise unchanged', (a[:12] + a[13:], ok_b), (b[:12] + b[13:], True))
a, ok_a = cmd(new, [0x3A, 1, 2]); b, ok_b = cmd(base, [0x3A, 1, 2])
check('0x3A set: [12] = version, rest unchanged', (a[12], a[:12] + a[13:], ok_a), (ver, b[:12] + b[13:], True))
for c in (0x80, 0x3B):
    a, ok_a = cmd(new, [c]); b, _ = cmd(base, [c])
    check(f'cmd {c:#x} untouched', (a, ok_a), (b, True))
print('FAILS', fails); sys.exit(1 if fails else 0)
