"""Unicorn 测试 patch_soc_fastscan.py。usage: emu_soc_fastscan.py fastscan.raw scanstat.raw"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
sys.path.insert(0, __file__.rsplit('/', 1)[0])
import patch_soc_fastscan as fs

B = 0x1000200
STOP = 0x1000100
img = open(sys.argv[1], 'rb').read()
ref = open(sys.argv[2], 'rb').read()
CFG = 0x219DC
RAW, STABLE, CNTS = 0x20F4A, 0x20F5F, 0x20F20


def mk(image):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, image)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(0xF873C, struct.pack('<H', 0xFFEF))
    mu.mem_write(CFG + 0x1B, b'\x01')          # 去抖 1
    return mu


def call(mu, fn, until=STOP, count=400000):
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(fn | 1, until, count=count)
    if until != STOP:
        return True
    return (mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and
            [mu.reg_read(r) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)]
            == [0x4444, 0x5555, 0x6666, 0x7777])


fails = 0
def check(name, got, want):
    global fails
    if got != want: fails += 1
    print(f"{'OK ' if got == want else 'BAD'} {name}: got {got} want {want}")
rd = lambda mu, a, n: bytes(mu.mem_read(a, n))


# 1. 定时器 2 周期：96 MHz 下原来 192000 个时钟（2 ms），现在 96000（1 ms）
def period(image):
    mu = mk(image)
    mu.reg_write(UC_ARM_REG_R0, 96_000_000); mu.reg_write(UC_ARM_REG_R1, 2)
    mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    start = fs.PERIOD                    # 定时器 2 设置函数开头（往前找 push {…, lr}）
    while image[start - B + 1] != 0xB5:
        start -= 2
    assert fs.PERIOD - start <= 0x20
    is_muls = lambda a: image[a - B + 1] == 0x43 and image[a - B] & 0xC0 == 0x40
    need = 1 if is_muls(fs.PERIOD - 2) else 2     # 算完周期要做两次乘法；有的固件第一次放在 lsls 前面
    end = fs.PERIOD + 2
    while need:
        need -= is_muls(end)
        end += 2
    mu.emu_start(start | 1, end, count=100000)
    return mu.reg_read(UC_ARM_REG_R0)
check('timer2 period (ref)', period(ref), 192000)
check('timer2 period (new)', period(img), 96000)

# 2. 中断表指向包装
check('vector -> W', struct.unpack('<I', img[fs.VEC - B:fs.VEC - B + 4])[0], fs.CAVE_W | 1)


# 3. 包装奇偶交替：每两次中断调一次原处理，每次都扫键；标志初值任意。
#    有线模式下只扫键的那次还要处理按键 + 发送；无线模式不处理；按次数计时的函数只在原处理里跑
def bl_target(image, at):
    b = image[at - B:at - B + 4]
    if len(b) < 4 or (b[1] & 0xF8) != 0xF0 or (b[3] & 0xD0) != 0xD0:
        return None
    hi, lo = b[0] | b[1] << 8, b[2] | b[3] << 8
    s_ = hi >> 10 & 1
    off = s_ << 24 | (1 - ((lo >> 13 & 1) ^ s_)) << 23 | (1 - ((lo >> 11 & 1) ^ s_)) << 22 | (hi & 0x3FF) << 12 | (lo & 0x7FF) << 1
    return at + 4 + off - (s_ << 25)

# 原厂定时器中断里调用的其他函数（宏播放、延时按键、各计时器……）：只扫键的那次一个都不许调
OTHER = {t for k in range(0, 0x100, 2) if (t := bl_target(ref, fs.ISR + k)) and t not in (fs.SCAN, fs.KEYS, fs.SEND)}
def ticks(toggle0, n, sleep=0, mode=6):
    mu = mk(img)
    mu.mem_write(fs.TOGGLE, bytes([toggle0]))
    mu.mem_write(fs.SLEEP + 0x16, bytes([sleep]))
    mu.mem_write(fs.MODE, bytes([mode]))
    names = {fs.ISR: 'isr', fs.SCAN: 'scan', fs.KEYS: 'keys', fs.SEND: 'send'}
    names.update({a: 'other' for a in OTHER})
    hits = dict.fromkeys(names.values(), 0)
    def hook(uc, addr, size, _):
        hits[names[addr]] += 1
        if addr != fs.SCAN:          # 其余函数只计数、直接返回（原处理本身另测）
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR))
    for addr in names: mu.hook_add(UC_HOOK_CODE, hook, begin=addr, end=addr + 1)
    ok = all(call(mu, fs.CAVE_W) for _ in range(n))
    return tuple(hits[k] for k in ('isr', 'scan', 'keys', 'send', 'other')) + (ok,)
check(f'original ISR calls other functions ({len(OTHER)})', len(OTHER) >= 3, True)
for t0 in (0x00, 0x01, 0xFF, 0x7A):
    check(f'wired, toggle init {t0:#04x}: 8 ticks -> isr/scan/keys/send/other',
          ticks(t0, 8), (4, 4, 4, 4, 0, True))
for m in (5, 0, 2):
    check(f'wireless mode {m}: odd ticks only scan', ticks(0, 8, mode=m), (4, 4, 0, 0, 0, True))
check('sleeping: odd ticks do nothing', ticks(0, 8, sleep=1), (4, 0, 0, 0, 0, True))

# 3b. 端到端：有线、只扫键的那次中断里，一个待处理的按下直接进键盘报告并清掉 changed
def odd_tick_press(mode):
    mu = mk(img)
    for _ in range(3): call(mu, fs.SCAN)                    # 读数稳定
    mu.mem_write(fs.MODE, bytes([mode])); mu.mem_write(0x204CC, b'\x02')   # USB 已配置
    mu.mem_write(fs.TOGGLE, b'\x00')                       # 下一次是奇数次
    col, row = 3, 2
    st = rd(mu, STABLE + col, 1)[0]
    mu.mem_write(STABLE + col, bytes([st & ~(1 << row) & 0xFF]))   # 稳定状态：这个键按下（0 = 按下）
    mu.mem_write(RAW + col, bytes([st & ~(1 << row) & 0xFF]))
    mu.mem_write(fs.CHANGED + col, bytes([1 << row]))
    before = rd(mu, 0x203E0, 0x10)
    ok = call(mu, fs.CAVE_W, count=2_000_000)
    if "-v" in sys.argv: print("   report", before.hex(), "->", rd(mu, 0x203E0, 0x10).hex())
    return rd(mu, fs.CHANGED + col, 1)[0], before != rd(mu, 0x203E0, 0x10), ok
check('wired odd tick: press processed into report', odd_tick_press(6), (0, True, True))
check('wireless odd tick: press left pending for full tick', odd_tick_press(5)[0::2], (1 << 2, True))

# 4. 原处理里的扫键改走 M（一次完整中断扫一次键）
mu = mk(img)
seen = []
mu.hook_add(UC_HOOK_CODE, lambda uc, a, s, _: seen.append(a), begin=fs.CAVE_M, end=fs.CAVE_M + 1)
mu.hook_add(UC_HOOK_CODE, lambda uc, a, s, _: seen.append(a), begin=fs.SCAN, end=fs.SCAN + 1)
ok = call(mu, fs.ISR, count=2_000_000)
check('full ISR: scans once via M, returns cleanly', (seen, ok), ([fs.CAVE_M, fs.SCAN], True))


# 5. M 不冲掉上次没处理的变化：第 5 列已有待处理 0x02，这次扫描又确认了 0x01
def merged(fn, image):
    mu = mk(image)
    for _ in range(3): call(mu, fs.SCAN)                    # 读数稳定下来
    col = 5
    raw = rd(mu, RAW + col, 1)[0]
    mu.mem_write(STABLE + col, bytes([raw ^ 0x01]))        # 稳定状态和读数差 1 位
    mu.mem_write(CNTS + col, b'\x01')                      # 去抖计数剩 1，这次确认
    mu.mem_write(fs.CHANGED, bytes(18))
    mu.mem_write(fs.CHANGED + col, b'\x02')                # 上次留下、还没处理的变化
    mu.mem_write(fs.CHANGED + 9, b'\x20')                  # 别的列也有
    ok = call(mu, fn)
    ch = rd(mu, fs.CHANGED, 18)
    return ch[col], ch[9], rd(mu, STABLE + col, 1)[0] == raw, ok
check('original scan overwrites pending change (the bug)', merged(fs.SCAN, img)[:2], (0x01, 0x20))
check('M keeps pending + new change', merged(fs.CAVE_M, img), (0x03, 0x20, True, True))


# 6. 扫键结果（读数、稳定状态、去抖计数）和扫描计数补丁镜像一致
def state(image, fn):
    mu = mk(image)
    for _ in range(4): call(mu, fn)
    return rd(mu, CNTS, 0x40), rd(mu, CFG + 0xE4, 4)
a, ca = state(img, fs.CAVE_M); b, cb = state(ref, fs.SCAN)
check('M scan state same as reference scan', a == b, True)
check('scan counter still counts (4 scans)', (struct.unpack('<I', ca)[0] - struct.unpack('<I', cb)[0]), 0)

# 7. 其余字节和输入镜像一样（只改了声明的范围）
diff = [i for i in range(len(img)) if img[i] != ref[i]]
allowed = [(fs.VEC, 4), (fs.PERIOD, 2), (fs.ISR_SCAN, 4), (fs.CAVE_M, fs.CAVE_END - fs.CAVE_M)]
outside = [hex(B + i) for i in diff if not any(a <= B + i < a + n for a, n in allowed)]
check('no bytes changed outside patch ranges', outside, [])

print('FAILS:', fails)
sys.exit(1 if fails else 0)
