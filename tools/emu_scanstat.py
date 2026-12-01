"""Unicorn 测试 patch_scanstat.py（旧款主板扫键计数器）。
usage: emu_scanstat.py scanstat.raw ref.raw   （ref = 同一条链上 patch_version 的输出）

- 定时器 1 周期两边都是原厂 12480 个时钟；
- 跑真实中断处理 0x101341E（外设、子函数打桩计数），无线 / 有线各 1000 轮：
  扫键、灯效帧（0x101695E；0x20089 bit2 → 一轮结束时 0x1016024 跑一帧）、无线计时 0x10174E6 次数和 ref 完全一样，
  计数器 +1000（从 0xFFFFFFF0 开始，跨过回绕）；r4–r7 / SP 每次都还原；
- 0x3A 应答：[8..11] = 计数器，[12] = 版本号，其余和 ref 一样；0x80 / 0x3B 不受影响。
"""
import sys, struct
from unicorn import *
from unicorn.arm_const import *
sys.path.insert(0, __file__.rsplit('/', 1)[0])
import patch_scanstat as fk

B, STOP = 0x1000200, 0x1000100
new, ref = open(sys.argv[1], 'rb').read(), open(sys.argv[2], 'rb').read()
ISR, SLOT, MODE, FLAGS = 0x101341E, 0x20087, 0x20338, 0x20089
STUBS = [0x1013332, 0x1010674, 0x101A136, 0x101324A, 0x101A12C, 0x1013366, 0x1016B2A, 0x10117BA,
         0x1011D24, 0x1012BDE, 0x10174E6, 0x1011048, 0x101782C, 0x10171EC, 0x101695E, 0x10169CC, 0x1016024]
fails = 0


def check(name, got, want):
    global fails
    ok = got == want if not callable(want) else want(got)
    if not ok: fails += 1
    print(f"{'OK ' if ok else 'BAD'} {name}: got {got}" + ('' if callable(want) else f' want {want}'))


def mk(image):
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, image)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    return mu


def period(image):
    mu = mk(image); got = []
    def hook(uc, a, s, u):
        if a == 0x101A17E:
            got.append(struct.unpack('<I', uc.mem_read(uc.reg_read(UC_ARM_REG_R0) + 4, 4))[0])
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
        elif a in (0x101A1D4, 0x101A136, 0x101C914):
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    mu.hook_add(UC_HOOK_CODE, hook)
    mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(0x1010444 | 1, STOP, count=1000)
    return got


def isr_run(image, mode, cycles):
    mu = mk(image)
    calls = {a: 0 for a in STUBS}
    frames = [0]
    def hook(uc, a, s, u):
        if a in calls:
            calls[a] += 1
            if a == 0x1016024:                        # 灯效执行：bit2 置位才跑一帧并清掉它
                f = uc.mem_read(FLAGS, 1)[0]
                if f & 4: frames[0] += 1
                uc.mem_write(FLAGS, bytes([f & ~4]))
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
    mu.hook_add(UC_HOOK_CODE, hook)
    mu.mem_write(MODE, bytes([mode, mode]))
    mu.mem_write(fk.CNT, struct.pack('<I', 0xFFFFFFF0))
    bad_regs = 0
    for _ in range(cycles * 19):
        mu.reg_write(UC_ARM_REG_SP, 0x2F000)
        for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
            mu.reg_write(r, v)
        mu.reg_write(UC_ARM_REG_LR, STOP | 1)
        mu.emu_start(ISR | 1, STOP, count=5000)
        if mu.reg_read(UC_ARM_REG_SP) != 0x2F000 or [mu.reg_read(r) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)] != [0x4444, 0x5555, 0x6666, 0x7777]:
            bad_regs += 1
    cnt = (struct.unpack('<I', mu.mem_read(fk.CNT, 4))[0] - 0xFFFFFFF0) & 0xFFFFFFFF
    return {'scan': calls[0x1011D24], 'light': calls[0x101695E], 'frames': frames[0], 'wireless': calls[0x10174E6],
            'cnt': cnt, 'bad_regs': bad_regs, 'slot': mu.mem_read(SLOT, 1)[0]}


def cmd(image, body, cnt=0x12345678):
    mu = mk(image)
    mu.mem_write(0xF873C, struct.pack('<H', 0xFFEF))
    mu.mem_write(0x200EC, b'\x01' + bytes(19))
    mu.mem_write(fk.CNT, struct.pack('<I', cnt))
    mu.hook_add(UC_HOOK_CODE, lambda uc, a, s, u: uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1) if a == 0x1011FD6 else None)
    pkt = bytearray(64); pkt[:len(body)] = body; pkt[4] = 0xEE; pkt[8:12] = b'\xee' * 4
    pkt[7] = (0xFF - sum(pkt[:7])) & 0xFF
    mu.mem_write(0x20F64, bytes(pkt))
    mu.reg_write(UC_ARM_REG_SP, 0x2F000)
    for r, v in ((UC_ARM_REG_R4, 0x4444), (UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_LR, STOP | 1)
    mu.emu_start(0x101940E | 1, STOP, count=50000)
    ok = mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and [mu.reg_read(r) for r in (UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)] == [0x4444, 0x5555, 0x6666, 0x7777]
    return bytes(mu.mem_read(0x20F64, 16)), ok


N = 1000
check('timer period ref', period(ref), [12480])
check('timer period new', period(new), [12480])
for mode, name in ((0, 'wireless'), (4, 'wired')):
    r, n = isr_run(ref, mode, N), isr_run(new, mode, N)
    print(f'   ref {name}: {r}\n   new {name}: {n}')
    check(f'{name}: scan every cycle', (r['scan'], n['scan']), (N, N))
    check(f'{name}: scan counter', (r['cnt'], n['cnt']), (0, N))
    check(f'{name}: everything else same as ref', {k: v for k, v in n.items() if k != 'cnt'}, {k: v for k, v in r.items() if k != 'cnt'})
    check(f'{name}: lighting every cycle', (n['light'], n['frames']), (N, N))
    check(f'{name}: registers / stack restored', n['bad_regs'], 0)

for body in ([0x3A, 0], [0x3A, 1, 2]):
    a, ok_a = cmd(new, body); b, ok_b = cmd(ref, body)
    check(f'0x3A {body}: [8..11] = counter', (a[8:12].hex(), ok_a), ('78563412', True))
    check(f'0x3A {body}: rest same as ref (incl. version)', a[:8] + a[12:], b[:8] + b[12:])
for c in (0x80, 0x3B):
    a, ok_a = cmd(new, [c]); b, _ = cmd(ref, [c])
    check(f'cmd {c:#x} untouched', (a, ok_a), (b, True))
print('FAILS', fails); sys.exit(1 if fails else 0)
