"""三模开关坏了的键盘：用 Fn+小键盘 / * - 切换 有线 / 2.4G / 蓝牙，不再读硬件开关。
usage: patch_modekeys.py in.raw out.raw   （in 应该已经带救砖入口）"""
import sys, struct
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from patch_backdoor import bl, B

READ_MODE = 0x1010CA6          # 原来读开关的函数
BT_LOGIC = 0x1010CC4           # 原函数里“蓝牙档：取记住的通道”那段，结尾 bx lr
CONN_SUB_CHECK = 0x1011FFA     # 连接按键处理里 `cmp r1,#1; bne return`
CAVE_A = 0x101F640             # 新的读模式
CAVE_B = 0x101F660             # 新的热键
SW = 0x21F00                   # [0]=魔数 0xA5，[1]=模式（0=2.4G，4=有线，5=蓝牙）
DEFAULT_MODE = 4               # 冷启动时魔数不对，默认有线
FN_TABLES = (0x2C920, 0x2CB20, 0x2CD20, 0x2CF20)
FN_KEYS = {0x16C: 4, 0x184: 0, 0x19C: 5}   # 小键盘 / → 有线，* → 2.4G，- → 蓝牙

def h(*vals): return b''.join(struct.pack('<H', v) for v in vals)

def cave_a():
    c = bytearray()
    c += h(0xB500)                      # +0  push {lr}
    c += h(0x4906)                      # +2  ldr r1, [pc, #24] -> +28
    c += h(0x7808)                      # +4  ldrb r0, [r1]
    c += h(0x28A5)                      # +6  cmp r0, #0xA5
    c += h(0xD105)                      # +8  bne +22（没初始化，用默认）
    c += h(0x7848)                      # +10 ldrb r0, [r1, #1]
    c += h(0x2805)                      # +12 cmp r0, #5
    c += h(0xD101)                      # +14 bne +20（2.4G 或有线，直接返回）
    c += bl(CAVE_A + 16, BT_LOGIC)      # +16 bl 蓝牙通道逻辑
    c += h(0xBD00)                      # +20 pop {pc}
    c += h(0x2000 | DEFAULT_MODE)       # +22 movs r0, #DEFAULT
    c += h(0xBD00)                      # +24 pop {pc}
    c += h(0xBF00)                      # +26 nop
    c += struct.pack('<I', SW)          # +28
    assert len(c) == 32
    return bytes(c)

def cave_b():
    # 进入时：r0=模式值（动作第 3 字节），r1=子类型，r4=是否按下，栈上是处理函数的 {r0,r1,r4,r5,lr}
    c = bytearray()
    c += h(0x2901)                      # +0  cmp r1, #1
    c += h(0xD100)                      # +2  bne +6
    c += h(0x4770)                      # +4  bx lr（子类型 1：回原处理）
    c += h(0x2902)                      # +6  cmp r1, #2
    c += h(0xD105)                      # +8  bne +22（其他子类型：直接返回）
    c += h(0x2C00)                      # +10 cmp r4, #0
    c += h(0xD003)                      # +12 beq +22（松开不处理）
    c += h(0x4A02)                      # +14 ldr r2, [pc, #8] -> +24
    c += h(0x23A5)                      # +16 movs r3, #0xA5
    c += h(0x7013)                      # +18 strb r3, [r2]
    c += h(0x7050)                      # +20 strb r0, [r2, #1]
    c += h(0xBD3C)                      # +22 pop {r2, r3, r4, r5, pc}（处理函数原来的收尾）
    c += struct.pack('<I', SW)          # +24
    assert len(c) == 28
    return bytes(c)

def apply(img):
    o = lambda a: a - B
    # 1. 读开关函数开头改成 push {lr}; bl CAVE_A; pop {pc}
    assert img[o(READ_MODE):o(READ_MODE) + 8] == bytes.fromhex('ca48818bc90604d4'), img[o(READ_MODE):o(READ_MODE) + 8].hex()
    img[o(READ_MODE):o(READ_MODE) + 8] = h(0xB500) + bl(READ_MODE + 2, CAVE_A) + h(0xBD00)
    # 2. 子类型判断改成 bl CAVE_B
    assert img[o(CONN_SUB_CHECK):o(CONN_SUB_CHECK) + 4] == h(0x2901, 0xD13E), img[o(CONN_SUB_CHECK):o(CONN_SUB_CHECK) + 4].hex()
    img[o(CONN_SUB_CHECK):o(CONN_SUB_CHECK) + 4] = bl(CONN_SUB_CHECK, CAVE_B)
    # 3. 代码洞
    for a, code in ((CAVE_A, cave_a()), (CAVE_B, cave_b())):
        assert all(x == 0 for x in img[o(a):o(a) + len(code)]), "cave not empty"
        img[o(a):o(a) + len(code)] = code
    # 4. Fn 层
    for t in FN_TABLES:
        for off, mode in FN_KEYS.items():
            assert img[t + off:t + off + 4] == bytes(4), (hex(t + off), img[t + off:t + off + 4].hex())
            img[t + off:t + off + 4] = bytes([0x0E, 0x02, mode, 0x00])
    return img

if __name__ == '__main__':
    img = bytearray(open(sys.argv[1], 'rb').read())
    assert img[0x1F400:0x1F402] == bytes.fromhex('10b5'), "input has no backdoor"
    open(sys.argv[2], 'wb').write(apply(img))
    print('ok')
