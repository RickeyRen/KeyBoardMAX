"""Unicorn 测试 patch_btkeys.py：Fn+Q/W/E/R 认实际模式。
usage: emu_btkeys.py new.raw stock.raw

跑完整的连接按键处理 0x1011FEA（`0E 00 v`，v = 0–3，按下 / 松开），比较 0x20339（要切去的模式）和 0x2059C（按着标志）：
1. 只用开关：和原厂固件在同一开关位置下逐项相同
2. 只用快捷键：和原厂固件在“开关拨到快捷键选的那一档”时逐项相同，不管实际开关在哪
3. 两者都用：开关没动跟快捷键；开关被拨动跟开关
4. r4、r5、SP 还原
"""
import struct
import sys
from unicorn import *
from unicorn.arm_const import *

B, STOP = 0x1000200, 0x1000100
HANDLER = 0x1011FEA
CFG, LAST, STATE, HOLD = 0x20400, 0x21F00, 0x20338, 0x2059C
GPIO = {'wired': 0x0010, '24g': 0x0008, 'bt': 0x0000}
VIRT = {4: 'wired', 0: '24g', 5: 'bt'}
new = open(sys.argv[1], 'rb').read()
stock = open(sys.argv[2], 'rb').read()
fails = 0


def check(name, got, want):
    global fails
    if got != want:
        fails += 1
        print(f'BAD {name}: got {got} want {want}')
    return got == want


def run(img, hw, cur, v, pressed, src=1, mode=4, last=None, ch=2):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(CFG + 1, bytes([ch]))
    mu.mem_write(CFG + 0x1E, bytes([mode, src]))
    if last is not None: mu.mem_write(LAST, bytes([0xA5, last]))
    mu.mem_write(0xF873C, struct.pack('<H', 0xFFE7 | GPIO[hw]))
    mu.mem_write(STATE, bytes([cur, 0xEE]))
    mu.mem_write(HOLD, struct.pack('<I', 0x100))
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    mu.reg_write(UC_ARM_REG_R0, 0x0E | v << 16)
    mu.reg_write(UC_ARM_REG_R1, pressed)
    mu.reg_write(UC_ARM_REG_R4, 0x4444); mu.reg_write(UC_ARM_REG_R5, 0x5555)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(HANDLER | 1, STOP, count=20000)
    ok = (mu.reg_read(UC_ARM_REG_SP), mu.reg_read(UC_ARM_REG_R4), mu.reg_read(UC_ARM_REG_R5)) == (0x2F000, 0x4444, 0x5555)
    return mu.mem_read(STATE + 1, 1)[0], struct.unpack('<I', mu.mem_read(HOLD, 4))[0], ok


CASES = [(cur, v, p) for cur in (0, 1, 2, 3, 4) for v in range(4) for p in (1, 0)]
n = 0

# 1. 只用开关 = 原厂
for hw in GPIO:
    for cur, v, p in CASES:
        n += 1
        check(f'switch-only hw={hw} cur={cur} v={v} p={p}', run(new, hw, cur, v, p, src=1), run(stock, hw, cur, v, p))

# 2. 只用快捷键 = 原厂开关在快捷键那一档
for mode, virt in VIRT.items():
    for hw in GPIO:
        for cur, v, p in CASES:
            n += 1
            check(f'hotkey-only mode={mode} hw={hw} cur={cur} v={v} p={p}',
                  run(new, hw, cur, v, p, src=2, mode=mode), run(stock, virt, cur, v, p))

# 3. 两者都用
hwpos = {'wired': 4, '24g': 0, 'bt': 5}
for mode, virt in VIRT.items():
    for hw in GPIO:
        for cur, v, p in CASES:
            n += 2
            check(f'both unchanged mode={mode} hw={hw} cur={cur} v={v} p={p}',
                  run(new, hw, cur, v, p, src=0, mode=mode, last=hwpos[hw]), run(stock, virt, cur, v, p))
            moved = next(x for x in hwpos.values() if x != hwpos[hw])
            check(f'both moved mode={mode} hw={hw} cur={cur} v={v} p={p}',
                  run(new, hw, cur, v, p, src=0, mode=mode, last=moved), run(stock, hw, cur, v, p))

# 关键场景单独打印：开关在 2.4G 档、Fn+- 切到蓝牙，按下 Fn+W
got = run(new, '24g', 1, 2, 1, src=2, mode=5)
print('hotkey bt, switch at 2.4G, Fn+W down:', f'0x20339={got[0]}', f'0x2059C={got[1]:#x}')
check('Fn+W selects channel 2 and sets hold bit', got, (2, 0x104, True))
got = run(stock, '24g', 1, 2, 1)
check('stock ignores Fn+W off the BT position', got, (0xEE, 0x100, True))

print(f'{n} comparisons, FAILS {fails}')
sys.exit(1 if fails else 0)
