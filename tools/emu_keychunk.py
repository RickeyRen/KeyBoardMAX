"""Unicorn 测试 patch_keychunk.py（经 2.4G 接收器分段读写键位表）。
usage: emu_keychunk.py old.raw

直接调 CAVE_K（和命令分发默认分支进来时一样：r1=0、r4=0x200EC、栈上是分发函数的 {r4,lr}）：
1. 0x3B / 0xBB 读：应答 [4..19] = Flash 键位表对应 16 字节，[3]=0；参数不对 [3]=1；忙标志保持、长度 0x40
2. 0x3C 装入：缓冲区 0x20FA4 = 这个配置档 Flash 里的 512 字节
3. 0x3C 改：[8..] 写进缓冲区对应槽位；字节数 0 / 13、越过 512 都拒绝；应答 [4] = 无线包长度
4. 0x3C 提交：不是激活配置档拒绝；是的话 0x200E3 = 1
5. 校验和不对：清忙标志；0x3A 照旧交给 CAVE_C；别的命令清忙标志
6. r5–r7、SP 还原
"""
import sys
from unicorn import *
from unicorn.arm_const import *
sys.path.insert(0, __file__.rsplit('/', 1)[0])
import patch_keychunk as kc
import patch_modesrc as ms
from thumbasm import bl_bytes

B, STOP = 0x1000200, 0x1000100
BUSY = 0x200EC
img = open(sys.argv[1], 'rb').read()
fails = 0


def check(name, got, want):
    global fails
    ok = got == want
    if not ok: fails += 1
    print(f"{'OK ' if ok else 'BAD'} {name}: got {got} want {want}")


def mk():
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x40000); mu.mem_write(B, img)
    mu.mem_write(STOP, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    for p in range(3):          # 每个配置档的键位表填可辨认的内容
        mu.mem_write(kc.KEYMAP + p * 512, bytes((p * 64 + i * 7) & 0xFF for i in range(512)))
    mu.mem_write(kc.RXLEN, b'\x16')
    return mu


def flash(p):
    return bytes((p * 64 + i * 7) & 0xFF for i in range(512))


def cmd(mu, body, good_sum=True, active=0):
    p = bytearray(64)
    p[:len(body)] = body
    p[7] = (0xFF - sum(p[:7])) & 0xFF if good_sum else 0x12
    mu.mem_write(ms.CMDBUF, bytes(p))
    mu.mem_write(BUSY, b'\x01')
    mu.mem_write(ms.CFG, bytes([active]))
    sp = 0x2F000 - 8
    mu.mem_write(sp, (0x77777777).to_bytes(4, 'little') + (STOP | 1).to_bytes(4, 'little'))
    mu.reg_write(UC_ARM_REG_SP, sp)
    for r, v in ((UC_ARM_REG_R5, 0x5555), (UC_ARM_REG_R6, 0x6666), (UC_ARM_REG_R7, 0x7777)):
        mu.reg_write(r, v)
    mu.reg_write(UC_ARM_REG_R4, BUSY); mu.reg_write(UC_ARM_REG_R1, 0)
    mu.emu_start(kc.CAVE_K | 1, STOP, count=200_000)
    regs = [mu.reg_read(r) for r in (UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7)] == [0x5555, 0x6666, 0x7777]
    ok = regs and mu.reg_read(UC_ARM_REG_SP) == 0x2F000 and mu.reg_read(UC_ARM_REG_R4) == 0x77777777
    return bytes(mu.mem_read(ms.CMDBUF, 64)), mu.mem_read(BUSY, 1)[0], ok


check('CMD_DEFAULT -> CAVE_K', img[ms.CMD_DEFAULT - B:ms.CMD_DEFAULT - B + 4], bl_bytes(ms.CMD_DEFAULT, kc.CAVE_K))

# 1. 读
mu = mk()
for c in (0x3B, 0xBB):
    r, busy, ok = cmd(mu, [c, 1, 10])
    check(f'{c:#x} read p1 slot 10', (r[3], r[4:20], busy, ok), (0, flash(1)[40:56], 1, True))
    check(f'{c:#x} reply length 0x40', int.from_bytes(mu.mem_read(BUSY + 0xC, 4), 'little'), 0x40)
r, _, ok = cmd(mu, [0xBB, 2, 124])
check('read last 16 bytes of p2', (r[3], r[4:20], ok), (0, flash(2)[496:512], True))
for bad in ([0xBB, 3, 0], [0xBB, 0, 125]):
    r, busy, ok = cmd(mu, bad)
    check(f'read {bad} rejected', (r[3], busy, ok), (1, 1, True))

# 2. 装入
mu = mk()
mu.mem_write(kc.STAGING, b'\xEE' * 512)
r, busy, ok = cmd(mu, [0xBC, 0, 2])
check('load p2 -> staging', (r[3], bytes(mu.mem_read(kc.STAGING, 512)) == flash(2), busy, ok), (0, True, 1, True))
check('write reply [4] = radio packet length', r[4], 0x16)
r, _, _ = cmd(mu, [0xBC, 0, 3])
check('load p3 rejected', r[3], 1)

# 3. 改
data = bytes(range(0xA0, 0xAC))
r, _, ok = cmd(mu, [0xBC, 1, 102, 4, 0, 0, 0, 0] + list(data[:4]))
st = bytes(mu.mem_read(kc.STAGING, 512))
want = bytearray(flash(2)); want[408:412] = data[:4]
check('put slot 102 n=4', (r[3], st == bytes(want), r[8:12], ok), (0, True, data[:4], True))
r, _, _ = cmd(mu, [0xBC, 1, 0, 12, 0, 0, 0, 0] + list(data))
want[0:12] = data
check('put slot 0 n=12', (r[3], bytes(mu.mem_read(kc.STAGING, 512)) == bytes(want)), (0, True))
r, _, _ = cmd(mu, [0xBC, 1, 127, 4, 0, 0, 0, 0] + list(data[:4]))
want[508:512] = data[:4]
check('put slot 127 n=4 (last)', (r[3], bytes(mu.mem_read(kc.STAGING, 516)) == bytes(want) + bytes(mu.mem_read(kc.STAGING + 512, 4))), (0, True))
before = bytes(mu.mem_read(kc.STAGING, 520))
for bad in ([0xBC, 1, 127, 8], [0xBC, 1, 0, 13], [0xBC, 1, 0, 0], [0xBC, 9, 0, 1]):
    r, _, ok = cmd(mu, bad + [0] * 4 + list(data))
    check(f'{bad} rejected, staging untouched', (r[3], bytes(mu.mem_read(kc.STAGING, 520)) == before, ok), (1, True, True))

# 4. 提交
mu = mk()
r, _, _ = cmd(mu, [0xBC, 2, 1], active=0)
check('commit non-active profile rejected', (r[3], mu.mem_read(kc.COMMIT, 1)[0]), (1, 0))
r, busy, ok = cmd(mu, [0xBC, 2, 1], active=1)
check('commit active profile sets 0x200E3', (r[3], mu.mem_read(kc.COMMIT, 1)[0], busy, ok), (0, 1, 1, True))

# 5. 别的命令
mu = mk()
r, busy, ok = cmd(mu, [0xBB, 1, 10], good_sum=False)
check('bad checksum clears busy', (busy, ok), (0, True))
mu.mem_write(ms.CFG + ms.CFG_SRC, b'\x02')
r, busy, _ = cmd(mu, [0x3A, 0])
check('0x3A still handled by CAVE_C', (r[2], busy), (2, 1))
r, busy, _ = cmd(mu, [0x55, 0])
check('other command clears busy', busy, 0)
print('FAILS', fails); sys.exit(1 if fails else 0)
