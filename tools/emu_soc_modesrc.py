"""Unicorn 测试 patch_soc_modesrc.py。usage: emu_soc_modesrc.py image.raw <default: both|switch|hotkey>"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
img = open(sys.argv[1], 'rb').read()
DEFAULT = {'both': 0, 'switch': 1, 'hotkey': 2}[sys.argv[2]]
STOP = 0x1000100
CFG, CFGX = 0x219DC, 0x219DC + 0xE0
LAST, MODE, SRC = CFGX + 0x1D, CFGX + 0x1E, CFGX + 0x1F
DIRTY, BUSY, BUF, CUR = 0x20478, 0x2048D, 0x21ADC, 0x20B10
GPIO = {'wired': 0x0008, '24g': 0x0010, 'bt': 0x0000, 'bt11': 0x0018}
SKIP = (0x1020DE4, 0x10146C8, 0x1012B00, 0x1013046, 0x1017882)   # 原厂切换后的重连、指示灯等


def mk(src=0xFF, mode=0xFF, last=0xFF, hw='wired', ch=1):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(CFG + 0x1E, bytes([ch]))
    mu.mem_write(LAST, bytes([last, mode, src]))
    mu.mem_write(0xF873C, struct.pack('<H', 0xFFE7 | GPIO[hw]))
    mu.hook_add(UC_HOOK_CODE, lambda uc, a, s, u: uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1) if a in SKIP else None)
    return mu


def call(mu, fn, r0=0, r1=0):
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    mu.reg_write(UC_ARM_REG_R0, r0); mu.reg_write(UC_ARM_REG_R1, r1)
    mu.reg_write(UC_ARM_REG_R4, 0x4444); mu.reg_write(UC_ARM_REG_R5, 0x5555)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(fn | 1, STOP, count=50000)
    ok = mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and mu.reg_read(UC_ARM_REG_R4) == 0x4444 and mu.reg_read(UC_ARM_REG_R5) == 0x5555
    return mu.reg_read(UC_ARM_REG_R0), ok


fails = 0
def check(name, got, want):
    global fails
    if got != want: fails += 1
    print(f"{'OK ' if got == want else 'BAD'} {name}: got {got} want {want}")

rb = lambda mu, a, n=1: bytes(mu.mem_read(a, n))
READ = 0x1015232
HW = {'wired': 6, '24g': 5, 'bt': 2, 'bt11': 2}   # 蓝牙档：记住的通道 2

# 1. 只用开关
for hw in HW:
    check(f'switch-only hw={hw}', call(mk(src=1, mode=5, ch=2, hw=hw), READ), (HW[hw], True))
# 2. 只用快捷键
for m, want in ((6, 6), (5, 5), (7, 2), (0xFF, 6), (3, 6)):
    for hw in ('wired', '24g', 'bt'):
        check(f'hotkey-only mode={m} hw={hw}', call(mk(src=2, mode=m, ch=2, hw=hw), READ), (want, True))
mu = mk(src=2, mode=7, ch=9)
check('hotkey BT, bad channel → 0', call(mu, READ), (0, True))
# 3. 两者都用
mu = mk(src=0, mode=5, last=0xFF, hw='wired')
check('both first boot → switch', (call(mu, READ), rb(mu, LAST, 2)), ((6, True), bytes([6, 6])))
mu = mk(src=0, mode=5, last=6, hw='wired')
check('both switch unchanged → hotkey', call(mu, READ), (5, True))
mu = mk(src=0, mode=5, last=6, hw='bt', ch=1)
check('both switch moved → switch', (call(mu, READ), rb(mu, MODE), rb(mu, DIRTY)), ((1, True), b'\x07', b'\x00'))
# 4. 默认值（配置是 0xFF）
want = {0: 5, 1: 6, 2: 5}[DEFAULT]   # 开关在有线没动过、快捷键选了 2.4G：只用开关时有线，其余 2.4G
check(f'src 0xFF → default {sys.argv[2]}', call(mk(src=0xFF, mode=5, last=6, hw='wired'), READ), (want, True))

# 5. 快捷键：0E 02 v 00，r1 = 是否按下
act = lambda sub, v: 0x0E | sub << 8 | v << 16
for v in (6, 5, 7):
    mu = mk(src=2, mode=0xFF)
    _, ok = call(mu, 0x101789E, act(2, v), 1)
    check(f'Fn hotkey {v}', (rb(mu, MODE), rb(mu, DIRTY), ok), (bytes([v]), b'\x01', True))
mu = mk(src=2, mode=0xFF)
_, ok = call(mu, 0x101789E, act(2, 6), 0)
check('Fn hotkey release', (rb(mu, MODE), rb(mu, DIRTY), ok), (b'\xff', b'\x00', True))
mu = mk(src=1, mode=6)
_, ok = call(mu, 0x101789E, act(2, 5), 1)
check('switch-only: hotkey ignored', (rb(mu, MODE), rb(mu, DIRTY), ok), (b'\x06', b'\x00', True))
mu = mk(src=0xFF, mode=6)
_, ok = call(mu, 0x101789E, act(2, 5), 1)
check('src 0xFF hotkey', rb(mu, MODE), b'\x05' if DEFAULT != 1 else b'\x06')
# 原厂 Fn+W（0E 00 01）开关在蓝牙档：通道 1
mu = mk(hw='bt'); mu.mem_write(CUR, b'\x06')
_, ok = call(mu, 0x101789E, act(0, 1), 1)
check('stock Fn+W still works', (rb(mu, CFG + 0x1E), ok), (b'\x01', True))
# 原厂子类型 1 正常返回
mu = mk(); mu.mem_write(CUR, b'\x05')
_, ok = call(mu, 0x101789E, act(1, 0), 1)
check('sub=1 returns', ok, True)

# 6. 命令 0x3A，走完整分发 0x10226A6
def cmd(mu, body):
    pkt = bytearray(64); pkt[:len(body)] = body; pkt[4] = 0xEE
    pkt[7] = (0xFF - sum(pkt[:7])) & 0xFF
    mu.mem_write(BUF, bytes(pkt))
    _, ok = call(mu, 0x10226A6)
    return rb(mu, BUF, 8), struct.unpack('<II', rb(mu, 0x204A0, 8)), rb(mu, BUSY), ok

mu = mk(src=2, mode=5, last=6); mu.mem_write(CUR, b'\x05')
buf, resp, busy, ok = cmd(mu, [0x3A, 0])
check('0x3A get', (buf[2:5], resp, busy, rb(mu, DIRTY), ok), (bytes([2, 5, 5]), (0x40, 0), b'\x01', b'\x00', True))
mu = mk(src=0xFF, mode=0xFF); mu.mem_write(CUR, b'\x06')
buf, *_ = cmd(mu, [0x3A, 0])
check('0x3A get default', buf[2:5], bytes([DEFAULT, 0xFF, 6]))
for s in (0, 1, 2):
    mu = mk(src=2, mode=5, last=0xFF, hw='wired'); mu.mem_write(CUR, b'\x05')   # 当前 2.4G（快捷键选的）
    buf, resp, busy, ok = cmd(mu, [0x3A, 1, s])
    check(f'0x3A set {s}', (buf[2:5], rb(mu, SRC), rb(mu, LAST), rb(mu, DIRTY), busy, ok),
          (bytes([s, 5, 5]), bytes([s]), b'\x06', b'\x01', b'\x01', True))
    if s != 1:
        check(f'  after set {s} mode kept', call(mu, READ), (5, True))
mu = mk(src=2, mode=6, hw='bt', ch=3); mu.mem_write(CUR, b'\x03')
cmd(mu, [0x3A, 1, 0])
check('set both while BT ch3 keeps BT', (rb(mu, MODE), call(mu, READ)), (b'\x07', (3, True)))
mu = mk(src=1)
buf, resp, busy, ok = cmd(mu, [0x3A, 1, 3])
check('0x3A set invalid', (buf[2], rb(mu, SRC), rb(mu, DIRTY), ok), (1, b'\x01', b'\x00', True))
mu = mk(src=1)
buf, resp, busy, ok = cmd(mu, [0x3B, 1, 2])
check('unknown 0x3B', (buf[4], busy, resp, ok), (0xEE, b'\x00', (0, 0), True))
mu = mk(); mu.mem_write(CUR, b'\x06')
buf, resp, busy, ok = cmd(mu, [0x80])
check('0x80 rev unchanged', (buf[1:3], busy, ok), (bytes([9, 1]), b'\x01', True))
print('FAILS', fails); sys.exit(1 if fails else 0)
