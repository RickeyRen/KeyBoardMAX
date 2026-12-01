"""Y98/D98 SoC 版（909_v109）：扫键从每 2 ms 提到每 1 ms。
必须打在 patch_soc_scanstat.py 的输出上（叠加）。
usage: patch_soc_fastscan.py scanstat.raw out.raw

原厂调度：
- 定时器 2 周期 = 2 ms（0x101E5CA：clk/1e6 × 1000 × 2），中断处理 0x101E606（中断表 0x10102F8）。
- 0x101E606 每次：扫键 0x10172E4 → 处理按键 0x101948E → … → 按模式发报告；
  同时累加好几个软件计时器（0x20D44+9/+10/+11、每 5 次一次的任务、0x2073C+0x20 倒计时、休眠计数）。
  直接把定时器改快，这些计时器（休眠、灯效节拍等）都会跟着变成两倍速，所以不这么做。

本补丁：
1. 0x101E5DA `lsls r1,r1,#3`（×1000）改成 `#2`（×500）：定时器 2 变成 1 ms。
2. 中断表 0x10102F8 改指向包装 W：每两次中断，一次调原来的 0x101E606（节奏还是 2 ms，所有计时器不变），
   另一次只扫键（休眠中 0x20D44+0x16 != 0 时不扫，和原处理一致）。
3. 扫键函数确认一列的变化时是“赋值” changed[col] = raw ^ stable，不是“或”。原厂每次扫完立刻处理，所以没事；
   现在两次扫描之间不处理，后一次会冲掉前一次留下的变化，同一列两个键 1 ms 内先后变化就会丢键。
   所以扫键都走 M：先存下 18 列 changed，扫完再或回去。0x101E606 里的 `bl 扫键`（0x101E610）也改成 bl M。

4. 有线模式下，只扫键的那次也处理按键、发 USB 报告，报告也能做到每 1 ms 一次（真 1000 Hz）。
   处理按键只在有变化时逐个处理事件，发送按“待发送”标志位写端点，多调不改变任何计时；
   宏播放、延时按键这些按调用次数计时的函数不在这次里调。无线模式发送和计时绑在一起，保持只扫键。

效果：扫描率 500 → 1000 Hz；有线模式报告间隔 2 → 1 ms。
"""
import sys
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from thumbasm import Asm, bl_bytes
import patch_soc_scanstat as ss

B = 0x1000200
SCAN = 0x10172E4
ISR = 0x101E606                 # 定时器 2 原中断处理
VEC = 0x10102F8                 # 中断表里定时器 2 那一项
PERIOD = 0x101E5DA              # lsls r1,r1,#3
ISR_SCAN = 0x101E610            # 0x101E606 里的 bl 扫键
CHANGED = 0x20F74               # 18 列“待处理变化”（稳定状态 0x20F5F + 0x15）
SLEEP = 0x20D44                 # +0x16 非 0：休眠中，原处理不扫键
TOGGLE = ss.ms.CFG + 0xE8       # 奇偶标志，配置结构体里没人用的字节（计数器占 +0xE4..+0xE7）
MODE, WIRED = 0x20B10, 6          # 当前模式，6 = 有线
KEYS = 0x101948E                # 处理按键：把 changed 里的变化变成报告，只按事件动作
SEND = 0x1014ED6                # 有线时调 0x1023704：按“待发送”标志把报告写进 USB 端点
CAVE_M, CAVE_W, CAVE_END = 0x1033540, 0x1033580, 0x1033600


def cave_m():
    """扫一次键，但不冲掉上次没处理的变化。保留 r4-r7。"""
    a = Asm(CAVE_M)
    a.push([4, 5], lr=True)
    a.sub_sp(20)
    a.ldr_lit(4, CHANGED)
    a.movs(5, 0)
    a.label('save')
    a.ldrb_r(0, 4, 5)
    a.add_sp(1)
    a.strb_r(0, 1, 5)
    a.adds_i8(5, 1)
    a.cmp(5, 18)
    a.blt('save')
    a.bl(SCAN)
    a.movs(5, 0)
    a.label('merge')
    a.ldrb_r(0, 4, 5)
    a.add_sp(1)
    a.ldrb_r(1, 1, 5)
    a.orrs(0, 1)
    a.strb_r(0, 4, 5)
    a.adds_i8(5, 1)
    a.cmp(5, 18)
    a.blt('merge')
    a.add_sp_i(20)
    a.pop([4, 5], pc=True)
    return a.assemble()


def cave_w():
    """定时器 2 中断（1 ms）：奇偶交替。
    偶数次：原处理（扫键、处理按键、发报告、所有按次数计时的逻辑，节奏仍是 2 ms）。
    奇数次：扫键；有线模式下再处理按键（0x101948E）并发 USB 报告（0x1014ED6）。
    宏播放（0x1016EDC）、延时按键（0x10195D4）、无线发送、各计时器只在偶数次跑。"""
    a = Asm(CAVE_W)
    a.push([4], lr=True)
    a.ldr_lit(1, TOGGLE)
    a.ldrb(0, 1)
    a.movs(2, 1)
    a.eors(0, 2)
    a.strb(0, 1)
    a.lsls(3, 0, 31)                # 只看最低位：开机从 Flash 载入的初值可能是任意值
    a.beq('full')
    a.ldr_lit(0, SLEEP)
    a.ldrb(0, 0, 0x16)
    a.cmp(0, 0)
    a.bne('out')
    a.bl(CAVE_M)
    a.ldr_lit(0, MODE)
    a.ldrb(0, 0)
    a.cmp(0, WIRED)
    a.bne('out')
    a.bl(KEYS)
    a.bl(SEND)
    a.b('out')
    a.label('full')
    a.bl(ISR)
    a.label('out')
    a.pop([4], pc=True)
    return a.assemble()


def apply(img):
    o = lambda x: x - B
    def put(addr, expect, new):
        cur = bytes(img[o(addr):o(addr) + len(expect)])
        assert cur == expect, f'{addr:#x}: {cur.hex()} != {expect.hex()}'
        img[o(addr):o(addr) + len(new)] = new
    put(PERIOD, bytes.fromhex('c900'), bytes.fromhex('8900'))
    put(ISR_SCAN, bl_bytes(ISR_SCAN, SCAN), bl_bytes(ISR_SCAN, CAVE_M))
    put(VEC, (ISR | 1).to_bytes(4, 'little'), (CAVE_W | 1).to_bytes(4, 'little'))
    for addr, code, nxt in ((CAVE_M, cave_m(), CAVE_W), (CAVE_W, cave_w(), CAVE_END)):
        assert addr + len(code) <= nxt, f'cave {addr:#x} too big ({len(code)})'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code
    return img


RANGES = ss.RANGES + ''.join(f',{a - B:#x}-{a - B + n:#x}' for a, n in
                             ((VEC, 4), (PERIOD, 2), (ISR_SCAN, 4), (CAVE_M, CAVE_END - CAVE_M)))

if __name__ == '__main__':
    img = bytearray(open(sys.argv[1], 'rb').read())
    open(sys.argv[2], 'wb').write(apply(img))
    print('ok sizes', len(cave_m()), len(cave_w()))
    print('flash_soc.py ranges:', RANGES)
