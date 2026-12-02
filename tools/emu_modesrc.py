"""Unicorn 测试 patch_modesrc.py 的结果。usage: emu_modesrc.py modesrc.raw"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
img = open(sys.argv[1], 'rb').read()
STOP = 0x1000100
CFG, LAST, DIRTY, BUF, BUSY, STATE = 0x20400, 0x21F00, 0x200DC, 0x20F64, 0x200EC, 0x20338
GPIO = {'wired': 0x0010, '24g': 0x0008, 'bt': 0x0000}   # bit4 / bit3


def mk(src=0, mode=4, hw='wired', last=None, ch=1):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(CFG + 1, bytes([ch]))
    mu.mem_write(CFG + 0x1E, bytes([mode, src]))
    if last is not None: mu.mem_write(LAST, bytes(last))
    mu.mem_write(0xF873C, struct.pack('<H', 0xFFE7 | GPIO[hw]))
    mu.hook_add(UC_HOOK_CODE, lambda uc, a, s, u: uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1) if a == 0x1011FD6 else None)
    return mu


def call(mu, fn, r0=0, r1=0, r4=0x4444, r5=0x5555):
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R0, r0), (UC_ARM_REG_R1, r1), (UC_ARM_REG_R4, r4), (UC_ARM_REG_R5, r5)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(fn | 1, STOP, count=20000)
    ok = mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and mu.reg_read(UC_ARM_REG_R4) == r4 and mu.reg_read(UC_ARM_REG_R5) == r5
    return mu.reg_read(UC_ARM_REG_R0), ok


fails = 0
def check(name, got, want):
    global fails
    if got != want: fails += 1
    print(f"{'OK ' if got == want else 'BAD'} {name}: got {got} want {want}")

rb = lambda mu, a, n=1: bytes(mu.mem_read(a, n))
HW = {'wired': 4, '24g': 0, 'bt': 2}   # 蓝牙档：记住的通道 2

# 1. 只用开关：完全跟开关走，忽略快捷键模式
for hw in HW:
    mu = mk(src=1, mode=0 if hw != '24g' else 4, hw=hw, ch=2)
    check(f'switch-only hw={hw}', call(mu, 0x1010CA6), (HW[hw], True))

# 2. 只用快捷键：忽略开关
for m, want in ((4, 4), (0, 0), (5, 2), (9, 4)):
    for hw in HW:
        mu = mk(src=2, mode=m, hw=hw, ch=2)
        check(f'hotkey-only mode={m} hw={hw}', call(mu, 0x1010CA6), (want, True))

# 3. 两者都用
mu = mk(src=0, mode=0, hw='wired')              # 刚开机（没有魔数）：跟开关
check('both boot → follow switch', (call(mu, 0x1010CA6), rb(mu, LAST, 2), rb(mu, CFG + 0x1E)), ((4, True), bytes([0xA5, 4]), b'\x04'))
mu = mk(src=0, mode=0, hw='wired', last=[0xA5, 4])   # 开关没动、快捷键选了 2.4G：用快捷键
check('both switch unchanged → hotkey', call(mu, 0x1010CA6), (0, True))
mu = mk(src=0, mode=0, hw='bt', last=[0xA5, 4], ch=3)  # 开关拨到蓝牙：跟开关
check('both switch moved → switch', (call(mu, 0x1010CA6), rb(mu, CFG + 0x1E)), ((3, True), b'\x05'))
check('both switch moved, no dirty', rb(mu, DIRTY), b'\x00')

# 4. 快捷键按下：写配置并置保存标志；松开不动
def act(sub, v): return 0x0E | (sub << 8) | (v << 16)
for v in (4, 0, 5):
    mu = mk(mode=9)
    _, ok = call(mu, 0x1011FEA, act(2, v), 1)
    check(f'Fn hotkey {v}', (rb(mu, CFG + 0x1E), rb(mu, DIRTY), ok), (bytes([v]), b'\x01', True))
mu = mk(mode=9)
_, ok = call(mu, 0x1011FEA, act(2, 4), 0)
check('Fn hotkey release', (rb(mu, CFG + 0x1E), rb(mu, DIRTY), ok), (b'\x09', b'\x00', True))
mu = mk(hw='bt'); mu.mem_write(STATE, bytes([4, 4]))   # 原厂 Fn+Q/W/E 只在开关处于蓝牙档时生效
_, ok = call(mu, 0x1011FEA, act(0, 2), 1)
check('Fn+W (sub=0) unchanged', (rb(mu, STATE + 1), ok), (b'\x02', True))

# 5. 命令 0x3A，走完整命令分发
def cmd(mu, body, good_sum=True):
    pkt = bytearray(64); pkt[:len(body)] = body
    pkt[7] = (0xFF - sum(pkt[:7])) & 0xFF if good_sum else 0x12
    pkt[4] = pkt[4] if len(body) > 4 else 0xEE
    if good_sum: pkt[7] = (0xFF - sum(pkt[:7])) & 0xFF
    mu.mem_write(BUF, bytes(pkt)); mu.mem_write(BUSY, b'\x01' + bytes(19))
    _, ok = call(mu, 0x101940E)
    return rb(mu, BUF, 8), struct.unpack('<II', rb(mu, BUSY + 0xC, 8)), ok

mu = mk(src=0, mode=5, hw='wired', last=[0xA5, 4]); mu.mem_write(STATE, b'\x05')
buf, resp, ok = cmd(mu, [0x3A, 0])
check('0x3A get', (buf[2:5], resp, rb(mu, BUSY), rb(mu, DIRTY), ok), (bytes([0, 5, 5]), (0x40, 0), b'\x01', b'\x00', True))
for s in (0, 1, 2):
    mu = mk(src=1, mode=4, last=[0xA5, 4]); mu.mem_write(STATE, b'\x04')
    buf, resp, ok = cmd(mu, [0x3A, 1, s])
    check(f'0x3A set {s}', (buf[2:5], rb(mu, CFG + 0x1F), rb(mu, LAST), rb(mu, DIRTY), resp, rb(mu, BUSY), ok),
          (bytes([s, 4, 4]), bytes([s]), b'\xa5', b'\x01', (0x40, 0), b'\x01', True))
mu = mk(src=1)
buf, resp, ok = cmd(mu, [0xBA, 0])
check('0xBA get (2.4G alias)', (buf[0], buf[2:5], resp, rb(mu, BUSY), ok), (0xBA, buf[2:5], (0x40, 0), b'\x01', True))
buf, resp, ok = cmd(mu, [0xBD, 0])
check('0xBD not ours', (resp, rb(mu, BUSY), ok), ((0, 0), b'\x00', True))
buf, resp, ok = cmd(mu, [0x3A, 1, 3])
check('0x3A set invalid 3', (buf[2], rb(mu, CFG + 0x1F), rb(mu, DIRTY), ok), (1, b'\x01', b'\x00', True))
mu = mk(src=1)
buf, resp, ok = cmd(mu, [0x3A, 1, 2], good_sum=False)
check('0x3A bad checksum', (buf[4], rb(mu, CFG + 0x1F), rb(mu, DIRTY), resp, rb(mu, BUSY), ok), (0xEE, b'\x01', b'\x00', (0, 0), b'\x00', True))
mu = mk(src=1)
buf, resp, ok = cmd(mu, [0x3D, 1, 2])
check('unknown 0x3D untouched (0x3B/0x3C are patch_keychunk)', (buf[2], buf[4], resp, rb(mu, BUSY), ok), (2, 0xEE, (0, 0), b'\x00', True))
# 换切换方式不改变当前模式
mu = mk(src=2, mode=0, hw='wired'); mu.mem_write(STATE, b'\x00')        # 快捷键选了 2.4G，开关在有线
cmd(mu, [0x3A, 1, 0])
check('hotkey→both keeps 2.4G', (call(mu, 0x1010CA6), rb(mu, LAST, 2)), ((0, True), bytes([0xA5, 4])))
mu.mem_write(0xF873C, struct.pack('<H', 0xFFE7))                         # 之后真的拨到蓝牙：跟开关
check('then switch moved → BT', call(mu, 0x1010CA6), (1, True))
mu = mk(src=1, mode=4, hw='bt', ch=2); mu.mem_write(STATE, b'\x02')     # 只用开关、开关在蓝牙 2
cmd(mu, [0x3A, 1, 0])
check('switch→both keeps BT', (call(mu, 0x1010CA6), rb(mu, CFG + 0x1E)), ((2, True), b'\x05'))
mu = mk(src=1, mode=4, hw='24g'); mu.mem_write(STATE, b'\x00')
cmd(mu, [0x3A, 1, 2])
check('switch→hotkey keeps 2.4G', call(mu, 0x1010CA6), (0, True))
mu = mk(src=1, mode=4)
_, ok = call(mu, 0x1011FEA, act(2, 0), 1)
check('switch-only: hotkey ignored, no save', (rb(mu, CFG + 0x1E), rb(mu, DIRTY), ok), (b'\x04', b'\x00', True))
print('FAILS', fails)
sys.exit(1 if fails else 0)
