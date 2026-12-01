"""Unicorn 测试 patch_scan1k.py（旧款主板：定时器 3 定节拍，扫键放在灯光中断全黑的空档）。
usage: emu_scan1k.py scan1k.raw ref.raw   （ref = patch_scanstat 的输出）

1. 启动 0x1010444：定时器 1 照旧，再初始化定时器 3（PERIOD）、开中断 / 定时器、优先级 (16,2)、开 NVIC 16，DUE 清零。
2. 睡眠 CAVE_STOP（r0=14）：关 NVIC 14、16，关定时器 3。
3. 中断表 [16] = CAVE_ISR，只置 DUE。
4. 真实灯光中断 0x101341E（子函数打桩）：
   - DUE=0：哪一格都不扫；第 19 格灯效帧照旧；
   - DUE=1：正常灯光格在“全部列关（0x1010674）+ 锁存（0x101324A）之后、点亮这一列之前”扫一次并处理按键，DUE 清零；
     第 19 格也扫一次；4 µs 延时照做；r4–r7 / SP 还原；
   - 每扫 8 次在无线模式跑一次无线计时那 4 个函数，有线模式不跑；配对模式（5）不扫。
5. 扫键函数：同样的输入扫出来的状态和原来一样；扫键过程中列线不会被拉高（0x3F），扫完全是 0x3E。
"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
sys.path.insert(0, __file__.rsplit('/', 1)[0])
import patch_scan1k as sk
from thumbasm import bl_bytes

B, STOP = 0x1000200, 0x1000100
LED_ISR = 0x101341E
new, ref = open(sys.argv[1], 'rb').read(), open(sys.argv[2], 'rb').read()
COLS = [0x0A, 0x15, 0x16, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0x20, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29]
COLSET = {sk.GPIO + c for c in COLS}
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


def call(mu, entry, r0=0, r1=0, hook=None):
    hh = mu.hook_add(UC_HOOK_CODE, hook) if hook else None
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_R0, r0); mu.reg_write(UC_ARM_REG_R1, r1)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(entry | 1, STOP, count=2_000_000)
    if hh: mu.hook_del(hh)
    return (mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and
            [mu.reg_read(r) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)] == [0x4444, 0x5555, 0x6666, 0x7777])


SDK = {sk.TIM_INIT: 'init', sk.TIM_IRQ: 'irq', sk.TIM_EN: 'en', sk.NVIC_PRIO: 'prio', sk.NVIC_EN: 'nvic_en', sk.NVIC_DIS: 'nvic_dis'}


def sdk_calls(image, entry, r0=0):
    mu = mk(image); out = []
    mu.mem_write(sk.DUE, b'\x5a')
    def h(uc, a, s, u):
        if a in SDK:
            n, a0, a1 = SDK[a], uc.reg_read(UC_ARM_REG_R0), uc.reg_read(UC_ARM_REG_R1)
            if n == 'init':
                out.append(('init', uc.mem_read(a0, 1)[0], struct.unpack('<I', uc.mem_read(a0 + 4, 4))[0]))
            else:
                out.append((n, a0) if n in ('nvic_en', 'nvic_dis') else (n, a0, a1))
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    ok = call(mu, entry, r0=r0, hook=h)
    return out, ok, mu.mem_read(sk.DUE, 1)[0]


# 1–3
calls, ok, due = sdk_calls(new, 0x1010444)
check('start: calls', calls, [('init', 1, 12480), ('irq', 1, 1), ('en', 1, 1), ('nvic_en', 14),
                              ('init', 3, sk.PERIOD), ('irq', 3, 1), ('en', 3, 1), ('prio', 16, 2), ('nvic_en', 16)])
check('start: regs, DUE cleared', (ok, due), (True, 0))
calls, ok, _ = sdk_calls(new, sk.CAVE_STOP, r0=14)
check('stop: calls', (calls, ok), ([('nvic_dis', 14), ('nvic_dis', 16), ('en', 3, 0)], True))
for s in sk.STOP_SITES:
    check(f'stop site {s:#x} -> CAVE_STOP', new[s - B:s - B + 4], bl_bytes(s, sk.CAVE_STOP))
vec = struct.unpack('<I', new[sk.VECTORS + 4 * sk.IRQ - B:sk.VECTORS + 4 * sk.IRQ - B + 4])[0]
check('vector[16]', vec, sk.CAVE_ISR | 1)
mu = mk(new); mu.mem_write(sk.DUE, b'\x00')
ok = call(mu, sk.CAVE_ISR)
check('timer-3 ISR sets DUE', (mu.mem_read(sk.DUE, 1)[0], ok), (1, True))

# 4. 灯光中断
SCAN, LATCH, COLS_OFF = 0x1011D24, 0x101324A, 0x1010674
STUBS = {0x1013332, COLS_OFF, 0x101A136, LATCH, sk.DELAY, 0x1013366, 0x1016B2A, 0x10117BA,
         SCAN, sk.KEYS, 0x10174E6, 0x1011048, 0x101782C, 0x10171EC, 0x101695E, 0x10169CC, 0x1016024}
NAMES = {SCAN: 'scan', LATCH: 'latch', COLS_OFF: 'cols_off', sk.KEYS: 'keys', sk.DELAY: 'delay', 0x101695E: 'light',
         0x10174E6: 'hk'}


def slot(image, n, mode, due, div=0):
    mu = mk(image); events = []
    mu.mem_write(0x20338, bytes([mode, mode])); mu.mem_write(0x20087, bytes([n]))
    mu.mem_write(sk.DUE, bytes([due])); mu.mem_write(sk.DIV, bytes([div]))
    def h(uc, a, s, u):
        if a in NAMES: events.append(NAMES[a])
        if a in STUBS: uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    def w(uc, acc, a, sz, v, u):
        if a in COLSET and v & 0xFF == 0x3F: events.append('col_on')
    mu.hook_add(UC_HOOK_MEM_WRITE, w, begin=sk.GPIO, end=sk.GPIO + 0x40)
    ok = call(mu, LED_ISR, hook=h)
    return events, ok, mu.mem_read(sk.DUE, 1)[0], mu.mem_read(sk.DIV, 1)[0]


ev, ok, due, _ = slot(new, 3, 4, 0)
check('LED slot, DUE=0: no scan, delay kept', (ev.count('scan'), ev.count('delay'), ok), (0, 1, True))
ev, ok, due, _ = slot(new, 3, 4, 1)
order = [e for e in ev if e in ('cols_off', 'latch', 'scan', 'keys', 'delay', 'col_on')]
check('LED slot, DUE=1: cols off → latch → scan → keys → delay → column on', order,
      ['cols_off', 'latch', 'scan', 'keys', 'delay', 'col_on'])
check('LED slot, DUE=1: DUE cleared, regs', (due, ok), (0, True))
ev, ok, due, _ = slot(ref, 3, 4, 1)
check('ref LED slot: no scan', ev.count('scan'), 0)
for d in (0, 1):
    ev, ok, due, _ = slot(new, 0x12, 4, d)
    check(f'slot 19, DUE={d}: scans {d}, lighting frame kept', (ev.count('scan'), ev.count('keys'), ev.count('light'), due, ok),
          (d, d, 1, 0, True))
# 第 19 格算灯效帧期间又到了一拍：灯效帧之后的空档再扫一次
mu = mk(new); events = []
mu.mem_write(0x20338, b'\x04\x04'); mu.mem_write(0x20087, b'\x12'); mu.mem_write(sk.DUE, b'\x01')
def h(uc, a, s, u):
    if a in NAMES: events.append(NAMES[a])
    if a == 0x1016024: uc.mem_write(sk.DUE, b'\x01')     # 灯效帧算的时候定时器 3 又到了
    if a in STUBS: uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
ok = call(mu, LED_ISR, hook=h)
check('slot 19: scan, lighting frame, scan again after it', ([e for e in events if e in ('scan', 'light')], ok),
      (['scan', 'light', 'scan'], True))
ev, _, _, _ = slot(ref, 0x12, 4, 0)
check('ref slot 19: scan + keys + lighting', (ev.count('scan'), ev.count('keys'), ev.count('light')), (1, 1, 1))
ev, _, _, div = slot(new, 3, 0, 1, div=7)
check('wireless: 8th scan runs housekeeping', (ev.count('hk'), div), (1, 0))
ev, _, _, div = slot(new, 3, 0, 1, div=3)
check('wireless: other scans do not', (ev.count('hk'), div), (0, 4))
ev, _, _, div = slot(new, 3, 4, 1, div=7)
check('wired: no housekeeping', (ev.count('hk'), div), (0, 0))
ev, ok, due, _ = slot(new, 3, 5, 1)
check('pairing mode LED slot: not scanned by us', (ev.count('scan'), due, ok), (0, 1, True))


# 5. 扫键函数
def scan_state(image, inp):
    mu = mk(image)
    mu.mem_write(0x20400 + 0x1B, b'\x01')
    def rd(uc, acc, a, sz, v, u):
        uc.mem_write(0xF873C, struct.pack('<H', inp)); uc.mem_write(0xF873E, struct.pack('<H', 0xFFFF))
    mu.hook_add(UC_HOOK_MEM_READ, rd, begin=0xF873C, end=0xF8740)
    highs = []
    mu.hook_add(UC_HOOK_MEM_WRITE, lambda uc, acc, a, sz, v, u: highs.append(a) if a in COLSET and v & 0xFF == 0x3F else None,
                begin=sk.GPIO, end=sk.GPIO + 0x40)
    oks = [call(mu, SCAN) for _ in range(3)]
    end_cols = {mu.mem_read(a, 1)[0] for a in COLSET}
    return bytes(mu.mem_read(0x20530, 0x60)), all(oks), len(highs), end_cols


for inp in (0xFFFF, 0xFFFE, 0xDFFF):
    n_state, n_ok, n_high, n_end = scan_state(new, inp)
    r_state, _, r_high, _ = scan_state(ref, inp)
    check(f'scan input {inp:#x}: same state as ref, regs', (n_state == r_state, n_ok), (True, True))
    check(f'scan input {inp:#x}: columns never high (ref: {r_high} times), all off after', (n_high, n_end), (0, {0x3E}))
print('FAILS', fails); sys.exit(1 if fails else 0)
