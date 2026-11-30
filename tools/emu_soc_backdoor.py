"""Unicorn 测试 patch_soc_backdoor.py：跑真实的扫键函数。usage: emu_soc_backdoor.py backdoor.raw"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
img = open(sys.argv[1], 'rb').read()
ENTER_BOOT, READ_MODE_STORE, SITE, RET = 0x1021918, 0x10160E4, 0x1010558, 0x101055C
BUSY = 0x20478   # 扫键前检查的 7 个忙标志之一

def run(in3e, in3c, busy=False):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)          # ROM（延时函数等）：全是 bx lr
    mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, img)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    if busy: mu.mem_write(BUSY, b'\x01')
    def fill(uc, *a):
        uc.mem_write(0xF873C, struct.pack('<H', in3c)); uc.mem_write(0xF873E, struct.pack('<H', in3e))
    fill(mu)
    mu.hook_add(UC_HOOK_MEM_READ, fill, begin=0xF873C, end=0xF8740)
    ev = []
    def on_code(uc, addr, size, ud):
        if addr == ENTER_BOOT: ev.append('ENTER_BOOT'); uc.emu_stop()
        elif addr == READ_MODE_STORE: ev.append('READ_MODE'); uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    mu.hook_add(UC_HOOK_CODE, on_code)
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.emu_start(SITE | 1, RET, count=2_000_000)
    regs_ok = [mu.reg_read(r) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7, UC_ARM_REG_SP)] == [0x4444, 0x5555, 0x6666, 0x7777, 0x2F000]
    return ev, hex(mu.reg_read(UC_ARM_REG_PC)), regs_ok

fails = 0
for name, args, want in (('idle', (0xFFFF, 0xFFFF), ['READ_MODE']),
                         ('Esc held', (0xFFFF & ~0x4, 0xFFFF), ['ENTER_BOOT']),       # 行 0 = (in3e & 4) >> 2
                         ('other row held', (0xFFFF & ~0x2, 0xFFFF), ['READ_MODE']),
                         ('row 3 held', (0xFFFF, 0xFFFF & ~0x2000), ['READ_MODE']),
                         ('Esc held but scan busy', (0xFFFF & ~0x4, 0xFFFF, True), ['READ_MODE'])):
    ev, pc, ok = run(*args)
    good = ev == want and (ok or ev == ['ENTER_BOOT'])
    fails += not good
    print('OK ' if good else 'BAD', f'{name:24s}', ev, pc, 'regs ok' if ok else '')
print('FAILS', fails); sys.exit(1 if fails else 0)
