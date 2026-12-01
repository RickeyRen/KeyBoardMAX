"""旧款主板（634 v4.10）：用定时器 3 单独开一个约 1090 Hz 的扫键中断，打断送灯光数据的过程去扫键。
必须打在 patch_scanstat.py 之后（复用它的计数 + 扫键入口 CAVE_S）。
usage: patch_scan1k.py in.raw out.raw

背景（固件调研.md「1 kHz 独立扫键中断：可行性检查」）：定时器 1 中断（14 号，优先级 3 最低）19 格一轮，
每格都要逐位送灯光数据，第 19 格才扫键，实测一轮 8.16 ms（122.6 Hz）。

改动：
1. 启动：定时器 1 启动函数 0x1010444 最后的 `bl nvic_enable(14)`（0x101046A）→ bl CAVE_START：
   照做后再初始化定时器 3（周期 PERIOD，开中断、开定时器）、NVIC_SetPriority(16, 2)、nvic_enable(16)，
   并把 INLED 清零。开机（经救砖入口）和每次唤醒都会走这里。
2. 睡眠：两处 `bl nvic_disable(14)`（0x101199C、0x1011B52）→ bl CAVE_STOP：照做后再关 16 号中断和定时器 3。
3. 灯光中断入口 0x101055E 里 `bl 0x101341E`（0x1010568）→ bl CAVE_W：前后置 / 清 INLED；
   灯光中断跑完后如果有待处理的按键（PENDING），关住 16 号中断跑 CAVE_P 再打开。
4. 定时器 1 第 19 格：0x10134BC（scanstat 的 bl CAVE_S）改成 `b 0x10134EA; nop`，
   跳过扫键、按键处理和无线计时那几件事，灯效帧照旧。
5. 中断表 0x10102BC[16] → CAVE_ISR（定时器 n 对应中断 13+n，从 1、2 号推出）。CAVE_ISR：
   - 当前模式 0x20338[0] == 5（配对，原厂另有扫键路径）→ 返回；
   - 只有“正在灯光中断里（INLED）”或“定时器 1 开着（0xF0C48 bit4）”才扫键：固件在线程里停定时器 1 改配置 /
     写 Flash 的时候不扫，和原厂一样；
   - 保存 18 根列线的引脚配置 → CAVE_S（计数 + 扫键）→ 写回 18 根列线；
     上一次的按键还没处理（PENDING）时照样扫，但扫键对按键事件 0x20584[列] 是赋值，所以先存下来、扫完按位或回去，不丢键；
   - 每扫 8 次（约 7 ms，接近原厂 8.16 ms）置 HK_DUE；
   - 打断的是灯光中断（INLED）：只置 PENDING，按键处理等灯光中断跑完再做（不和灯效代码同时改灯效状态）；
     否则马上 CAVE_P。
   CAVE_P：0x200BD != 7 且 0x20338[0] == [1] 时 0x1012BDE（按键处理）；HK_DUE 时清掉并在非有线模式跑
   0x10174E6 / 0x1011048 / 0x101782C / 0x10171EC。
6. 扫键函数 0x1011D24：原来先把 18 根列线全拉高、每列读完再拉回高，列线高 = 这一列的灯亮，
   扫键时灯驱里当前那列的数据会在所有列上闪一下（原厂扫键前先把灯光数据清零，所以没事）。
   改成没在扫的列设成输入（0x40，上拉）：0x1011D58 `movs r1,#0x3F` → `#0x40`；0x1011DF2 同样改成 `#0x40`，
   后面行线还要拉高用的 r1 = 0x3F 由 0x1011DFE 处的 bl CAVE_X 补上（照做原来的 ldr r5,=0xF8700; movs r2,#0）。
内存：0x21F04 计数（scanstat）、0x21F08 INLED、0x21F09 分频计数、0x21F0A PENDING、0x21F0B HK_DUE。
"""
import struct
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes
import patch_scanstat as ss

B = 0x1000200
TIM_INIT, TIM_IRQ, TIM_EN = 0x101A17E, 0x101A1D4, 0x101A136
NVIC_PRIO, NVIC_EN, NVIC_DIS = 0x101C8C8, 0x101C914, 0x101C922
START_SITE, STOP_SITES, WRAP_SITE = 0x101046A, (0x101199C, 0x1011B52), 0x1010568
LED_ISR, SLOT_SCAN, SLOT_SKIP_TO = 0x101341E, 0x10134BC, 0x10134EA
VECTORS, TIMER, IRQ, PRIO = 0x10102BC, 3, 16, 2
TIM_CTRL = 0xF0C48
MODE, FLAG_BD, KEYS = 0x20338, 0x200BD, 0x1012BDE
HOUSEKEEP = (0x10174E6, 0x1011048, 0x101782C, 0x10171EC)
INLED, DIV, PENDING, HK_DUE = 0x21F08, 0x21F09, 0x21F0A, 0x21F0B
EVENTS = 0x20584                 # 扫键确认的按键变化（每列一字节，扫键是赋值，按键处理清位）
SCAN_ALLHI, SCAN_COLHI, SCAN_ROWS = 0x1011D58, 0x1011DF2, 0x1011DFE
PERIOD = 88000           # 定时器时钟 96 MHz（44000 实测 2178 Hz）→ 约 1090 Hz：1000 Hz 以上留余量，CPU 占用约 15%，去抖 1 次 ≈ 0.92 ms
HOUSEKEEP_EVERY = 8
GPIO = 0xF8700
COLS = [0x0A, 0x15, 0x16, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0x20, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29]
CAVE_START, CAVE_STOP, COL_TABLE = 0x101F8A0, 0x101F900, 0x101FA40
CAVE_W, CAVE_P, CAVE_X, CAVE_ISR, CAVE_END = 0x101FA60, 0x101FAA0, 0x101FB00, 0x101FB20, 0x101FC80


def cave_start():
    a = Asm(CAVE_START)
    a.push([4], lr=True)
    a.bl(NVIC_EN)                    # 原来的 nvic_enable(14)（r0 = 14）
    a.ldr_lit(1, INLED)
    a.movs(0, 0)
    a.strb(0, 1)
    a.strb(0, 1, PENDING - INLED)
    a.strb(0, 1, HK_DUE - INLED)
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


def cave_w():
    a = Asm(CAVE_W)
    a.push([4], lr=True)
    a.ldr_lit(4, INLED)
    a.movs(0, 1)
    a.strb(0, 4)
    a.bl(LED_ISR)
    a.movs(0, 0)
    a.strb(0, 4)
    a.ldrb(0, 4, PENDING - INLED)
    a.cmp(0, 0)
    a.beq('done')
    a.movs(0, IRQ); a.bl(NVIC_DIS)
    a.bl(CAVE_P)
    a.movs(0, 0)
    a.strb(0, 4, PENDING - INLED)
    a.movs(0, IRQ); a.bl(NVIC_EN)
    a.label('done')
    a.pop([4], pc=True)
    return a.assemble()


def cave_p():
    a = Asm(CAVE_P)
    a.push([4, 5], lr=True)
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
    a.ldr_lit(1, HK_DUE)
    a.ldrb(0, 1)
    a.cmp(0, 0)
    a.beq('done')
    a.movs(0, 0)
    a.strb(0, 1)
    a.ldrb(0, 5)
    a.cmp(0, 4)
    a.beq('done')
    for f in HOUSEKEEP:
        a.bl(f)
    a.label('done')
    a.pop([4, 5], pc=True)
    return a.assemble()


def cave_x():
    a = Asm(CAVE_X)
    a.ldr_lit(5, GPIO)               # 原：ldr r5,=0xF8700; movs r2,#0
    a.movs(2, 0)
    a.movs(1, 0x3F)                  # 后面把行线拉高要用
    a.bx_lr()
    return a.assemble()


def cave_isr():
    a = Asm(CAVE_ISR)
    a.push([4, 5, 6, 7], lr=True)
    a.ldr_lit(5, MODE)
    a.ldrb(0, 5)
    a.cmp(0, 5)
    a.beq('out')
    a.ldr_lit(4, INLED)
    a.ldrb(0, 4)
    a.cmp(0, 0)
    a.bne('go')
    a.ldr_lit(0, TIM_CTRL)
    a.ldr_(0, 0)
    a.lsls(0, 0, 27)                 # bit4 → bit31
    a.bpl('out')
    a.label('go')
    a.ldrb(5, 4, PENDING - INLED)    # r5 = 扫之前的 PENDING（这期间只会被更低优先级的 CAVE_W 改，不会变）
    a.sub_sp(40)                     # [0..17] 列线配置，[20..37] 未处理的按键事件
    a.ldr_lit(6, COL_TABLE)
    a.ldr_lit(7, GPIO)
    a.movs(4, 0)
    a.label('save')
    a.ldrb_r(0, 6, 4)
    a.ldrb_r(0, 7, 0)
    a.add_sp(1, 0)
    a.strb_r(0, 1, 4)
    a.ldr_lit(2, EVENTS)
    a.ldrb_r(0, 2, 4)
    a.add_sp(1, 20)
    a.strb_r(0, 1, 4)
    a.adds_i8(4, 1)
    a.cmp(4, len(COLS))
    a.blo('save')
    a.bl(ss.CAVE_S)                  # 计数 + 扫键
    a.movs(4, 0)
    a.label('rest')
    a.add_sp(1, 0)
    a.ldrb_r(0, 1, 4)
    a.ldrb_r(1, 6, 4)
    a.strb_r(0, 7, 1)
    a.cmp(5, 0)
    a.beq('nomerge')
    a.add_sp(1, 20)
    a.ldrb_r(0, 1, 4)
    a.ldr_lit(2, EVENTS)
    a.ldrb_r(1, 2, 4)
    a.orrs(0, 1)
    a.strb_r(0, 2, 4)
    a.label('nomerge')
    a.adds_i8(4, 1)
    a.cmp(4, len(COLS))
    a.blo('rest')
    a.add_sp_i(40)
    a.ldr_lit(4, INLED)
    a.ldrb(0, 4, DIV - INLED)
    a.adds_i8(0, 1)
    a.cmp(0, HOUSEKEEP_EVERY)
    a.blo('nodiv')
    a.movs(0, 1)
    a.strb(0, 4, HK_DUE - INLED)
    a.movs(0, 0)
    a.label('nodiv')
    a.strb(0, 4, DIV - INLED)
    a.ldrb(0, 4)
    a.cmp(0, 0)
    a.beq('now')
    a.movs(0, 1)
    a.strb(0, 4, PENDING - INLED)    # 打断了灯光中断：等它跑完再处理
    a.b('out')
    a.label('now')
    a.bl(CAVE_P)
    a.label('out')
    a.pop([4, 5, 6, 7], pc=True)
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
    put(WRAP_SITE, bl_bytes(WRAP_SITE, LED_ISR), bl_bytes(WRAP_SITE, CAVE_W))
    off = SLOT_SKIP_TO - (SLOT_SCAN + 4)
    put(SLOT_SCAN, bl_bytes(SLOT_SCAN, ss.CAVE_S), struct.pack('<HH', 0xE000 | (off >> 1), 0xBF00))
    put(SCAN_ALLHI, bytes([0x3F, 0x21]), bytes([0x40, 0x21]))          # movs r1,#0x3F → #0x40
    put(SCAN_COLHI, bytes([0x3F, 0x21]), bytes([0x40, 0x21]))
    put(SCAN_ROWS, bytes(img[o(SCAN_ROWS):o(SCAN_ROWS) + 2]) + bytes([0x00, 0x22]), bl_bytes(SCAN_ROWS, CAVE_X))
    vec = VECTORS + 4 * IRQ
    default = struct.unpack('<I', bytes(img[o(VECTORS + 4):o(VECTORS + 8)]))[0]
    put(vec, struct.pack('<I', default), struct.pack('<I', CAVE_ISR | 1))
    caves = ((CAVE_START, cave_start(), CAVE_STOP), (CAVE_STOP, cave_stop(), COL_TABLE),
             (COL_TABLE, bytes(COLS), CAVE_W), (CAVE_W, cave_w(), CAVE_P), (CAVE_P, cave_p(), CAVE_X),
             (CAVE_X, cave_x(), CAVE_ISR), (CAVE_ISR, cave_isr(), CAVE_END))
    for addr, code, nxt in caves:
        assert addr + len(code) <= nxt, f'cave {addr:#x} too big ({len(code)})'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code
    ranges = [(START_SITE, 4), (STOP_SITES[0], 4), (STOP_SITES[1], 4), (WRAP_SITE, 4), (SLOT_SCAN, 4), (vec, 4),
              (SCAN_ALLHI, 2), (SCAN_COLHI, 2), (SCAN_ROWS, 4), (CAVE_START, CAVE_END - CAVE_START)]
    return img, ','.join(f'{a - B:#x}-{a - B + n:#x}' for a, n in ranges)


if __name__ == '__main__':
    img, r = apply(bytearray(open(sys.argv[1], 'rb').read()))
    open(sys.argv[2], 'wb').write(img)
    print('extra ranges:', r)
