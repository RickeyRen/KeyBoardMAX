"""旧款主板（634 v4.10）：1000 Hz 以上扫键（实测 1184 Hz）。定时器 3 定节拍，扫键放在灯光中断里“全黑”的空档做。
必须打在 patch_scanstat.py 之后（复用它的计数 + 扫键入口 CAVE_S）。
usage: patch_scan1k.py in.raw out.raw

背景（固件调研.md）：定时器 1 中断（14 号）19 格一轮，前 18 格每格点亮一列灯（逐位送灯光数据 → 全部列关 →
锁存 → 等 4 µs → 点亮这一列），第 19 格全黑并扫键，实测一轮 8.16 ms（122.6 Hz）。
4.10.4–4.10.7 让定时器 3 中断在任意时刻打断去扫键，扫键那几十微秒会让正亮着的那一列变暗、或让上一列多亮，
每帧被打断的列不一样 → 灯光闪。所以改成：

1. 定时器 3（中断 16）每 PERIOD 个时钟（96 MHz）只置 DUE。启动挂在定时器 1 启动函数末尾 0x101046A
   （开机、唤醒都会走），睡眠时关中断 14 的两处（0x101199C、0x1011B52）一并关掉它。
2. 灯光中断里两处 `bl 0x101A12C`（4 µs 延时）→ bl CAVE_D：
   - 0x1013468：正常灯光格，全部列已关、新数据已锁存、这一列还没点亮；
   - 0x10134B8：第 19 格（全黑），原厂就在这之后扫键；
   - 0x101358C：第 19 格算完灯效帧（可能超过 1 ms）之后、一轮结束前的延时（全黑），把这段长空档切开。
   CAVE_D：DUE 时清掉 → CAVE_S（计数 + 扫键）→ 按键处理（0x200BD != 7 且 0x20338[0] == [1] 时 0x1012BDE）
   → 每 8 次在非有线模式跑无线计时那 4 个函数 → 照做 4 µs 延时。
   只是在全黑的时候多黑几十微秒，每一列亮的时长不变，不闪；整体约暗 6%。
   扫键在灯光中断里，和原厂一样：线程里停定时器 1 改配置 / 写 Flash 的时候不扫，和灯效代码不会同时跑。
3. 第 19 格原来的扫键：0x10134BC（scanstat 的 bl CAVE_S）改成 `b 0x10134EA; nop`，跳过扫键、按键处理和无线计时，灯效帧照旧。
4. 扫键函数 0x1011D24：原来先把 18 根列线全拉高、每列读完再拉回高。列线高 = 这一列的灯亮，空档里新数据
   已经锁存，拉高会串光。改成没在扫的列设成输入（0x40，上拉）：0x1011D58、0x1011DF2 `movs r1,#0x3F` → `#0x40`，
   后面行线还要拉高用的 r1 = 0x3F 由 0x1011DFE 的 bl CAVE_X 补上（照做原来的 ldr r5,=0xF8700; movs r2,#0）。
   扫完所有列都是 0x3E（关），接着灯光代码点亮这一列。
配对模式（5）走原厂另一条扫键路径，不受影响。内存：0x21F04 计数（scanstat）、0x21F09 分频、0x21F0C DUE。
"""
import struct
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes
import patch_scanstat as ss

B = 0x1000200
TIM_INIT, TIM_IRQ, TIM_EN = 0x101A17E, 0x101A1D4, 0x101A136
NVIC_PRIO, NVIC_EN, NVIC_DIS = 0x101C8C8, 0x101C914, 0x101C922
DELAY = 0x101A12C
START_SITE, STOP_SITES = 0x101046A, (0x101199C, 0x1011B52)
DARK_SITES = (0x1013468, 0x10134B8, 0x101358C)
SLOT_SCAN, SLOT_SKIP_TO = 0x10134BC, 0x10134EA
VECTORS, TIMER, IRQ, PRIO = 0x10102BC, 3, 16, 2
MODE, FLAG_BD, KEYS = 0x20338, 0x200BD, 0x1012BDE
HOUSEKEEP = (0x10174E6, 0x1011048, 0x101782C, 0x10171EC)
DIV, DUE = 0x21F09, 0x21F0C
PERIOD = 64000           # 定时器时钟 96 MHz → 节拍 1500 Hz；只在空档扫，两拍落在同一空档会合成一次，实测约 1.1 kHz 以上，见 固件调研.md
HOUSEKEEP_EVERY = 8
GPIO = 0xF8700
SCAN_ALLHI, SCAN_COLHI, SCAN_ROWS = 0x1011D58, 0x1011DF2, 0x1011DFE
CAVE_START, CAVE_STOP, CAVE_ISR, CAVE_D, CAVE_X, CAVE_END = 0x101F8A0, 0x101F900, 0x101F920, 0x101F940, 0x101F9E0, 0x101FA00


def cave_start():
    a = Asm(CAVE_START)
    a.push([4], lr=True)
    a.bl(NVIC_EN)                    # 原来的 nvic_enable(14)（r0 = 14）
    a.ldr_lit(1, DUE)
    a.movs(0, 0)
    a.strb(0, 1)
    a.sub_sp(8)
    a.movs(0, TIMER)
    a.add_sp(1, 0)
    a.strb(0, 1)
    a.ldr_lit(0, PERIOD)
    a.str_(0, 1, 4)
    a.add_sp(0, 0)                   # r0 = sp（定时器参数：[0] 编号，[4] 周期）
    a.bl(TIM_INIT)
    a.movs(0, TIMER); a.movs(1, 1); a.bl(TIM_IRQ)
    a.movs(0, TIMER); a.movs(1, 1); a.bl(TIM_EN)
    a.movs(0, IRQ); a.movs(1, PRIO); a.bl(NVIC_PRIO)
    a.movs(0, IRQ); a.bl(NVIC_EN)
    a.add_sp_i(8)
    a.pop([4], pc=True)
    return a.assemble()


def cave_stop():
    a = Asm(CAVE_STOP)
    a.push([4], lr=True)
    a.bl(NVIC_DIS)                   # 原来的 nvic_disable(14)
    a.movs(0, IRQ); a.bl(NVIC_DIS)
    a.movs(0, TIMER); a.movs(1, 0); a.bl(TIM_EN)
    a.pop([4], pc=True)
    return a.assemble()


def cave_isr():
    a = Asm(CAVE_ISR)
    a.ldr_lit(0, DUE)
    a.movs(1, 1)
    a.strb(1, 0)
    a.bx_lr()
    return a.assemble()


def cave_d():
    a = Asm(CAVE_D)
    a.push([4, 5], lr=True)
    a.ldr_lit(4, DUE)
    a.ldrb(0, 4)
    a.cmp(0, 0)
    a.beq('delay')
    a.movs(0, 0)
    a.strb(0, 4)
    a.bl(ss.CAVE_S)                  # 计数 + 扫键
    a.ldr_lit(5, MODE)
    a.ldr_lit(0, FLAG_BD)
    a.ldrb(0, 0)
    a.cmp(0, 7)
    a.beq('nokeys')
    a.ldrb(0, 5)
    a.ldrb(1, 5, 1)
    a.cmp_r(0, 1)
    a.bne('nokeys')
    a.bl(KEYS)
    a.label('nokeys')
    a.ldr_lit(4, DIV)
    a.ldrb(0, 4)
    a.adds_i8(0, 1)
    a.cmp(0, HOUSEKEEP_EVERY)
    a.blo('nodiv')
    a.movs(0, 0)
    a.strb(0, 4)
    a.ldrb(0, 5)
    a.cmp(0, 4)
    a.beq('delay')
    for f in HOUSEKEEP:
        a.bl(f)
    a.b('delay')
    a.label('nodiv')
    a.strb(0, 4)
    a.label('delay')
    a.movs(0, 4)                     # 原来的 4 µs 延时
    a.bl(DELAY)
    a.pop([4, 5], pc=True)
    return a.assemble()


def cave_x():
    a = Asm(CAVE_X)
    a.ldr_lit(5, GPIO)               # 原：ldr r5,=0xF8700; movs r2,#0
    a.movs(2, 0)
    a.movs(1, 0x3F)                  # 后面把行线拉高要用
    a.bx_lr()
    return a.assemble()


def apply(img):
    o = lambda x: x - B
    def put(addr, expect, new):
        cur = bytes(img[o(addr):o(addr) + len(expect)])
        assert cur == expect, f'{addr:#x}: {cur.hex()} != {expect.hex()}'
        img[o(addr):o(addr) + len(new)] = new
    put(START_SITE, bl_bytes(START_SITE, NVIC_EN), bl_bytes(START_SITE, CAVE_START))
    for s in STOP_SITES:
        put(s, bl_bytes(s, NVIC_DIS), bl_bytes(s, CAVE_STOP))
    for s in DARK_SITES:
        assert bytes(img[o(s) - 2:o(s)]) == bytes([0x04, 0x20]), f'{s:#x}: not preceded by movs r0,#4'
        put(s, bl_bytes(s, DELAY), bl_bytes(s, CAVE_D))
    off = SLOT_SKIP_TO - (SLOT_SCAN + 4)
    put(SLOT_SCAN, bl_bytes(SLOT_SCAN, ss.CAVE_S), struct.pack('<HH', 0xE000 | (off >> 1), 0xBF00))
    put(SCAN_ALLHI, bytes([0x3F, 0x21]), bytes([0x40, 0x21]))          # movs r1,#0x3F → #0x40
    put(SCAN_COLHI, bytes([0x3F, 0x21]), bytes([0x40, 0x21]))
    put(SCAN_ROWS, bytes(img[o(SCAN_ROWS):o(SCAN_ROWS) + 2]) + bytes([0x00, 0x22]), bl_bytes(SCAN_ROWS, CAVE_X))
    vec = VECTORS + 4 * IRQ
    default = struct.unpack('<I', bytes(img[o(VECTORS + 4):o(VECTORS + 8)]))[0]
    put(vec, struct.pack('<I', default), struct.pack('<I', CAVE_ISR | 1))
    caves = ((CAVE_START, cave_start(), CAVE_STOP), (CAVE_STOP, cave_stop(), CAVE_ISR), (CAVE_ISR, cave_isr(), CAVE_D),
             (CAVE_D, cave_d(), CAVE_X), (CAVE_X, cave_x(), CAVE_END))
    for addr, code, nxt in caves:
        assert addr + len(code) <= nxt, f'cave {addr:#x} too big ({len(code)})'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code
    ranges = [(START_SITE, 4), (STOP_SITES[0], 4), (STOP_SITES[1], 4)] + [(s, 4) for s in DARK_SITES] + [
              (SLOT_SCAN, 4), (vec, 4), (SCAN_ALLHI, 2), (SCAN_COLHI, 2), (SCAN_ROWS, 4), (CAVE_START, CAVE_END - CAVE_START)]
    return img, ','.join(f'{a - B:#x}-{a - B + n:#x}' for a, n in ranges)


if __name__ == '__main__':
    img, r = apply(bytearray(open(sys.argv[1], 'rb').read()))
    open(sys.argv[2], 'wb').write(img)
    print('extra ranges:', r)
