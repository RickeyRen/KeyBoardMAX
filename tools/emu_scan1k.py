"""Unicorn 测试 patch_scan1k.py（旧款主板定时器 3 独立扫键中断）。
usage: emu_scan1k.py scan1k.raw ref.raw   （ref = patch_scanstat 的输出）

1. 启动 0x1010444：定时器 1 照旧（12480），再初始化定时器 3（PERIOD）、开中断 / 定时器、优先级 (16,2)、开 NVIC 14 和 16，INLED 清零。
2. 睡眠 CAVE_STOP（r0=14）：关 NVIC 14、16，关定时器 3。
3. 灯光中断入口 0x101055E：调 0x101341E 时 INLED = 1，返回后 = 0；定时器 1 停 / 开照旧。
4. 第 19 格：不再扫键、不调 0x1012BDE / 无线计时，灯效帧（0x101695E）照旧。
5. 中断表 [16] = CAVE_ISR。新中断用真实扫键函数跑：
   - INLED=1：计数 +1、按键处理每次都调、列线配置（随便填的图案）原样写回、行线是扫键留下的；
   - 无线模式每 8 次跑一遍无线计时那 4 个函数，有线模式不跑；
   - INLED=0 且定时器 1 关着：什么都不做；定时器 1 开着：照常扫；配对模式（5）：什么都不做；
   - r4–r7 / SP 还原。
"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
sys.path.insert(0, __file__.rsplit('/', 1)[0])
import patch_scan1k as sk
import patch_scanstat as ss

B, STOP = 0x1000200, 0x1000100
new, ref = open(sys.argv[1], 'rb').read(), open(sys.argv[2], 'rb').read()
fails = 0


def check(name, got, want):
    global fails
    ok = got == want
    if not ok: fails += 1
    print(f"{'OK ' if ok else 'BAD'} {name}: got {got} want {want}")


def mk(image):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, image)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    mu.mem_write(0xF873C, b'\xff\xff\xff\xff')
    return mu


def call(mu, entry, r0=0, r1=0, hooks=None, stubs=(), log=None):
    def h(uc, a, s, u):
        if hooks and a in hooks: hooks[a](uc)
        if a in stubs:
            if log is not None:
                log.append((a, uc.reg_read(UC_ARM_REG_R0), uc.reg_read(UC_ARM_REG_R1)))
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    hh = mu.hook_add(UC_HOOK_CODE, h)
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_R0, r0); mu.reg_write(UC_ARM_REG_R1, r1)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(entry | 1, STOP, count=2_000_000)
    mu.hook_del(hh)
    return (mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and
            [mu.reg_read(r) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)] == [0x4444, 0x5555, 0x6666, 0x7777])


SDK = {sk.TIM_INIT: 'init', sk.TIM_IRQ: 'irq', sk.TIM_EN: 'en', sk.NVIC_PRIO: 'prio', sk.NVIC_EN: 'nvic_en', sk.NVIC_DIS: 'nvic_dis'}


def sdk_calls(image, entry, r0=0):
    mu = mk(image); out = []
    mu.mem_write(sk.INLED, b'\x5a')
    def h(uc, a, s, u):
        if a in SDK:
            n, a0, a1 = SDK[a], uc.reg_read(UC_ARM_REG_R0), uc.reg_read(UC_ARM_REG_R1)
            if n == 'init':
                out.append(('init', uc.mem_read(a0, 1)[0], struct.unpack('<I', uc.mem_read(a0 + 4, 4))[0]))
            else:
                out.append((n, a0) if n in ('nvic_en', 'nvic_dis') else (n, a0, a1))
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    mu.hook_add(UC_HOOK_CODE, h)
    ok = call(mu, entry, r0=r0)
    return out, ok, mu.mem_read(sk.INLED, 1)[0]


# 1. 启动
n_calls, ok, inled = sdk_calls(new, 0x1010444)
check('start: calls', n_calls, [('init', 1, 12480), ('irq', 1, 1), ('en', 1, 1), ('nvic_en', 14),
                                ('init', 3, sk.PERIOD), ('irq', 3, 1), ('en', 3, 1), ('prio', 16, 2), ('nvic_en', 16)])
check('start: regs, INLED cleared', (ok, inled), (True, 0))

# 2. 睡眠
s_calls, ok, _ = sdk_calls(new, sk.CAVE_STOP, r0=14)
check('stop: calls', (s_calls, ok), ([('nvic_dis', 14), ('nvic_dis', 16), ('en', 3, 0)], True))
img = bytearray(new)
for s in sk.STOP_SITES:
    from thumbasm import bl_bytes
    check(f'stop site {s:#x} -> CAVE_STOP', bytes(img[s - B:s - B + 4]), bl_bytes(s, sk.CAVE_STOP))

# 3. 灯光中断入口
mu = mk(new); seen = []
mu.mem_write(sk.INLED, b'\x00')
ok = call(mu, 0x101055E, hooks={sk.LED_ISR: lambda uc: seen.append(uc.mem_read(sk.INLED, 1)[0])},
          stubs=(sk.LED_ISR, sk.TIM_EN))
check('wrapper: INLED=1 during LED ISR, 0 after', (seen, mu.mem_read(sk.INLED, 1)[0], ok), ([1], 0, True))

# 4. 第 19 格
STUBS = [0x1013332, 0x1010674, 0x101A136, 0x101324A, 0x101A12C, 0x1013366, 0x1016B2A, 0x10117BA,
         0x1011D24, 0x1012BDE, 0x10174E6, 0x1011048, 0x101782C, 0x10171EC, 0x101695E, 0x10169CC, 0x1016024]
for name, image in (('ref', ref), ('new', new)):
    mu = mk(image); log = []
    mu.mem_write(0x20338, b'\x04\x04'); mu.mem_write(0x20087, b'\x12')
    ok = call(mu, sk.LED_ISR, stubs=STUBS, log=log)
    got = {hex(a): sum(1 for x in log if x[0] == a) for a in (0x1011D24, 0x1012BDE, 0x101695E, 0x1016024)}
    want = ({'0x1011d24': 1, '0x1012bde': 1, '0x101695e': 1, '0x1016024': 1} if name == 'ref'
            else {'0x1011d24': 0, '0x1012bde': 0, '0x101695e': 1, '0x1016024': 1})
    check(f'slot 19 ({name})', (got, ok), (want, True))

# 5. 新中断
vec = struct.unpack('<I', new[sk.VECTORS + 4 * sk.IRQ - B:sk.VECTORS + 4 * sk.IRQ - B + 4])[0]
check('vector[16]', vec, sk.CAVE_ISR | 1)
pattern = bytes((0x3E + (i % 3)) & 0xFF for i in range(len(sk.COLS)))


def isr(mode, inled, tim1_on, n):
    mu = mk(new); log = []
    mu.mem_write(0x20338, bytes([mode, mode]))
    mu.mem_write(sk.INLED, bytes([inled])); mu.mem_write(sk.DIV, b'\x00')
    mu.mem_write(ss.CNT, struct.pack('<I', 100))
    mu.mem_write(sk.TIM_CTRL, struct.pack('<I', 0xDCD | (0x10 if tim1_on else 0)))   # 定时器 0、2 开着；定时器 1 只看 bit4
    for c, v in zip(sk.COLS, pattern): mu.mem_write(sk.GPIO + c, bytes([v]))
    scanned = [0]
    oks = []
    for _ in range(n):
        oks.append(call(mu, sk.CAVE_ISR, hooks={0x1011D24: lambda uc: scanned.__setitem__(0, scanned[0] + 1)},
                        stubs=(sk.KEYS,) + sk.HOUSEKEEP, log=log))
    cols = bytes(mu.mem_read(sk.GPIO + c, 1)[0] for c in sk.COLS)
    cnt = struct.unpack('<I', mu.mem_read(ss.CNT, 4))[0] - 100
    counts = {hex(f): sum(1 for x in log if x[0] == f) for f in (sk.KEYS,) + sk.HOUSEKEEP}
    rows = {hex(sk.GPIO + r): mu.mem_read(sk.GPIO + r, 1)[0] for r in (0x0B, 0x0C, 0x0D, 0x10, 0x11, 0x12)}
    return scanned[0], cnt, counts, cols == pattern, all(oks), rows


s, c, k, colok, ok, rows = isr(0, 1, False, 16)
check('wireless, in LED ISR: scans / counter', (s, c), (16, 16))
check('wireless: key processing every scan, housekeeping every 8', k,
      {hex(sk.KEYS): 16, **{hex(f): 2 for f in sk.HOUSEKEEP}})
check('wireless: columns restored, regs', (colok, ok), (True, True))
print('   rows after scan:', rows)
s, c, k, colok, ok, _ = isr(4, 1, False, 16)
check('wired: scans, keys, no housekeeping', (s, c, k), (16, 16, {hex(sk.KEYS): 16, **{hex(f): 0 for f in sk.HOUSEKEEP}}))
check('wired: columns restored, regs', (colok, ok), (True, True))
s, c, k, colok, ok, _ = isr(4, 0, False, 4)
check('timer1 paused (critical section): nothing', (s, c, sum(k.values()), colok, ok), (0, 0, 0, True, True))
s, c, k, colok, ok, _ = isr(4, 0, True, 4)
check('timer1 running, between LED ISRs: scans', (s, c, colok, ok), (4, 4, True, True))
s, c, k, colok, ok, _ = isr(5, 1, True, 4)
check('pairing mode: nothing', (s, c, sum(k.values()), ok), (0, 0, 0, True))
print('FAILS', fails); sys.exit(1 if fails else 0)
