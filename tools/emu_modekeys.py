import sys, struct
from unicorn import *
from unicorn.arm_const import *
B = 0x1000200
img = open(sys.argv[1], 'rb').read()
STOP = 0x1000100          # 引导程序前面的空地址，当作“返回到这里就停”
SW = 0x21F00

def mk(sw=None, cfg1=1, sw_gpio=0xFFE7):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    if sw is not None: mu.mem_write(SW, bytes(sw))
    mu.mem_write(0x20401, bytes([cfg1]))
    mu.mem_write(0xF873C, struct.pack('<H', sw_gpio))   # 开关引脚：bit4=0,bit3=0 → 蓝牙档（卡住的位置）
    calls = []
    def on_code(uc, addr, size, ud):
        if addr == 0x1011FD6:   # 指示灯之类，跳过
            calls.append('fd6'); uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    mu.hook_add(UC_HOOK_CODE, on_code)
    return mu, calls

def call(mu, fn, r0=0, r1=0, r4=0x4444, r5=0x5555):
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    mu.reg_write(UC_ARM_REG_R0, r0); mu.reg_write(UC_ARM_REG_R1, r1)
    mu.reg_write(UC_ARM_REG_R4, r4); mu.reg_write(UC_ARM_REG_R5, r5)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(fn | 1, STOP, count=10000)
    ok = mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and mu.reg_read(UC_ARM_REG_R4) == r4 and mu.reg_read(UC_ARM_REG_R5) == r5
    return mu.reg_read(UC_ARM_REG_R0), ok

fails = 0
def check(name, got, want):
    global fails
    flag = 'OK ' if got == want else 'BAD'
    if got != want: fails += 1
    print(f'{flag} {name}: got {got} want {want}')

# 读模式
for sw, cfg1, want in ((None, 1, 4), ([0x12, 0x00], 1, 4), ([0xA5, 0], 1, 0), ([0xA5, 4], 1, 4),
                       ([0xA5, 5], 2, 2), ([0xA5, 5], 3, 3), ([0xA5, 5], 9, 1)):
    mu, _ = mk(sw, cfg1)
    r0, ok = call(mu, 0x1010CA6)
    check(f'read_mode sw={sw} cfg1={cfg1}', (r0, ok), (want, True))

# 热键：动作字节 0E 02 v 00，r1 = 是否按下
def act(sub, v): return 0x0E | (sub << 8) | (v << 16)
for v in (4, 0, 5):
    mu, calls = mk([0, 0])
    _, ok = call(mu, 0x1011FEA, act(2, v), 1)
    check(f'Fn hotkey press mode {v}', (bytes(mu.mem_read(SW, 2)), ok), (bytes([0xA5, v]), True))
mu, _ = mk([0, 0])
_, ok = call(mu, 0x1011FEA, act(2, 4), 0)
check('Fn hotkey release ignored', (bytes(mu.mem_read(SW, 2)), ok), (bytes([0, 0]), True))
# 原有子类型 1 和 0 不受影响（只看不写 SW、能正常返回）
mu, calls = mk([0, 0])
_, ok = call(mu, 0x1011FEA, act(1, 1), 1)
check('sub=1 untouched', (bytes(mu.mem_read(SW, 2)), ok), (bytes([0, 0]), True))
mu, calls = mk([0, 0])
mu.mem_write(0x20338, bytes([4, 4]))
_, ok = call(mu, 0x1011FEA, act(0, 2), 1, r5=0x5555)   # Fn+W，开关在蓝牙档
tgt = mu.mem_read(0x20339, 1)[0]
check('Fn+W (sub=0) still sets target BT2', (tgt, bytes(mu.mem_read(SW, 2)), ok), (2, bytes([0, 0]), True))
print('FAILS', fails)
