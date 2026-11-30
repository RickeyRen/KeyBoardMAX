import sys, struct
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
img = open(sys.argv[1], 'rb').read()
ENTER_BOOT, TIMER_START, SITE, RET = 0x1018C24, 0x1010444, 0x10104FA, 0x10104FE

def run(in3e, in3c):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)          # ROM：全是 bx lr
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, img)
    mu.mem_map(0x20000, 0x10000)
    mu.mem_map(0xF0000, 0x10000)
    # GPIO 输入（扫键读 0xF873C / 0xF873E）
    mu.mem_write(0xF873C, struct.pack('<H', in3c)); mu.mem_write(0xF873E, struct.pack('<H', in3e))
    # 每次写引脚模式时可能盖掉输入寄存器，读之前重新填
    def on_read(uc, access, addr, size, value, ud):
        if addr in (0xF873C, 0xF873E):
            uc.mem_write(0xF873C, struct.pack('<H', in3c)); uc.mem_write(0xF873E, struct.pack('<H', in3e))
    mu.hook_add(UC_HOOK_MEM_READ, on_read, begin=0xF873C, end=0xF8740)
    events = []
    def on_code(uc, addr, size, ud):
        if addr == ENTER_BOOT:
            events.append('ENTER_BOOT'); uc.emu_stop()
        elif addr == TIMER_START:
            events.append('TIMER_START'); uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    mu.hook_add(UC_HOOK_CODE, on_code)
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x20338), (UC_ARM_REG_R5, 1), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.emu_start(SITE | 1, RET, count=2_000_000)
    pc = mu.reg_read(UC_ARM_REG_PC)
    raw = mu.mem_read(0x2055A, 1)[0]
    regs = [hex(mu.reg_read(r)) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7, UC_ARM_REG_SP)]
    return events, hex(pc), hex(raw), regs

print('idle      :', run(0xFFFF, 0xFFFF))
print('Esc held  :', run(0xFFFF & ~0x4, 0xFFFF))   # bit0 = (in3e & 4) >> 2
print('other row :', run(0xFFFF & ~0x2, 0xFFFF))   # 第 1 行（` 键），不应触发
