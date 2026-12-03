"""把 SoC 主板（909_v109）的增强补丁移植到同芯片的别的键盘固件。

思路：909 的补丁脚本和仿真脚本就是“配方”。移植时把脚本里出现的 909 地址自动翻译成目标固件里的对应地址：
- 代码地址：取 909 里该地址前后的指令（屏蔽 BL 偏移和 PC 相对取数的偏移），在目标固件里投票找位置，相似度不够就报错；
- RAM 地址：找 909 里所有“ldr rX,=该地址”的指令，到目标固件的对应指令看它取的是哪个地址，多数票决定；
  没有直接引用的地址，用附近有票的地址的平移量；
- 型号配置（tools/profiles/<固件>.json）可以写死个别对应关系、替换原始字节的期望值、换掉板子相关的代码（三模开关解码）。
然后在翻译后的脚本上原样打补丁、跑仿真。每一处翻译都打印出来，供人核对。

usage: port_soc.py <型号配置.json> <原厂固件（解压后）> <输出镜像> [-v]
"""
import ast, collections, contextlib, hashlib, io, json, os, sys, types

T = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, T)
from thumbasm import Asm  # noqa: E402

B = 0x1000200
REF = os.path.join(os.path.dirname(T), 'firmware', 'stock', '909_v109.raw')
REF_SHA = '26c7d8f1e2129bc192c57953d3fd3bf8057eaf844eaf057d67e42fec5c187c54'
CODE = (0x1010000, 0x1033300)       # 909 主程序（不含我们放新代码的空白区）
CAVES = (0x1033300, 0x1033700)      # 909 上放新代码的空白区：整块搬到目标固件代码末尾之后
RAM = (0x20001, 0x22000)
MIN_SCORE = 0.85
CMD_DEFAULT = 0x1022852             # 909 命令分发默认分支 `movs r0,#0 ; ldr r1,=忙标志`（下一句 strb r0,[r1]）
CMD_ADAPTER = 0x380                 # 适配段在空白区里的位置（909 的新代码用到 +0x380 为止）


def _isbl(b, k):
    return k + 3 < len(b) and (b[k + 1] & 0xF8) == 0xF0 and (b[k + 3] & 0xD0) == 0xD0


def _mask(b):
    m = bytearray(b)
    k = 0
    while k < len(b) - 3:
        if _isbl(b, k):
            m[k:k + 4] = bytes(4)
            k += 4
        else:
            if (b[k + 1] & 0xF8) == 0x48:      # ldr rX,[pc,#imm]：偏移随布局变，不比
                m[k] = 0
            k += 2
    return bytes(m)


class Translator:
    def __init__(self, ref, tgt, profile):
        self.ref, self.tgt = ref, tgt
        self.rm, self.tm = _mask(ref), _mask(tgt)
        self.code_map = {int(k, 16): int(v, 16) for k, v in profile.get('code', {}).items()}
        self.ram_map = {int(k, 16): int(v, 16) for k, v in profile.get('ram', {}).items()}
        self.log = []
        self.failed = []
        self.version_digits = (0, 0)        # 原厂版本号（例如 1.08 → (0x08, 0x01)），找 0x80 应答用
        self.via = None                     # 经由参照：ref 是中间固件，909 地址先由 via 翻成它里面的地址
        self.cave = self._cave_base(tgt, profile)
        if 'cmd_default_jump' in profile:     # 命令分发默认分支是 `strb; b 收尾`：改挂到适配段（见 install_cmd_adapter）
            self.code_map.setdefault(CMD_DEFAULT, self.cave + CMD_ADAPTER)

    @staticmethod
    def _cave_base(img, profile):
        """代码末尾（0x10000 之后最长的全 0 段的起点）往后留 0x40、按 0x100 对齐；909 按这个规则正好是 0x1033300"""
        if 'cave_base' in profile:
            return int(profile['cave_base'], 16)
        best, i = (0, 0), 0x10000
        while i < 0x3FF00:
            if img[i] == 0:
                j = i
                while j < 0x3FF00 and img[j] == 0:
                    j += 1
                if j - i > best[1] - best[0]:
                    best = (i, j)
                i = j
            else:
                i += 1
        start = (best[0] + 0x40 + 0xFF) & ~0xFF
        assert best[1] - start >= CAVES[1] - CAVES[0], 'not enough free space after the code'
        return start + B

    def find_code(self, a, before=16, after=40):
        o = a - B
        lo = max(0x10000, o - before)
        pat = self.rm[lo:o + after]
        votes = collections.Counter()
        for k in range(0, len(pat) - 8, 2):
            s = pat[k:k + 8]
            if s.count(0) > 3:
                continue
            p, n = self.tm.find(s), 0
            while p != -1 and n < 8:
                votes[p - k] += 1
                p, n = self.tm.find(s, p + 1), n + 1
        best = None
        for pos, _ in votes.most_common(4):
            seg = self.tm[pos:pos + len(pat)]
            sc = sum(x == y for x, y in zip(seg, pat)) / len(pat)
            if best is None or sc > best[1]:
                best = (pos + (o - lo) + B, sc)
        return best or (None, 0.0)

    def _bl_target(self, at):
        b = self.tgt[at - B:at - B + 4]
        if not _isbl(b, 0):
            return None
        hi, lo = b[0] | b[1] << 8, b[2] | b[3] << 8
        s = hi >> 10 & 1
        j1, j2 = lo >> 13 & 1, lo >> 11 & 1
        off = s << 24 | (1 - (j1 ^ s)) << 23 | (1 - (j2 ^ s)) << 22 | (hi & 0x3FF) << 12 | (lo & 0x7FF) << 1
        if s:
            off -= 1 << 25
        return at + 4 + off

    # 按调用关系推出来的地址（909 地址 → 规则），比按字节相似更可靠
    DERIVED = {
        0x10160E4: ('bl at', 0x1010558),          # main 挂点调用的“读开关并存当前模式”
        0x1015232: ('first bl in', 0x10160E4),    # 它调用的第一个函数就是读开关
        0x10102F8: ('vector of', 0x101E606),      # 中断表里存着定时器 2 中断函数地址的那一格
        0x101948E: ('bl after scan in', 0x101E606),   # 定时器中断里紧跟在扫键后面调用的“处理按键”
        0x1021918: ('bl at, confirmed', 0x10227E2),  # 命令 0x7F 分支调用的“进刷机模式”，且和按函数本体找到的候选一致
        0x10183E2: ('fn case', None),             # 按键动作分发：类型 0x0A 的处理函数里，子类型 1（Fn）那一支的开头
        0x10178AA: ('conn cmp1', None),           # 类型 0x0E（连接键）处理函数里的 `cmp r0,#1; bne`
    }

    DISPATCH = 0x1018E36      # 909 的按键动作分发函数（r0 = 4 字节动作，按第 0 字节类型走 switch 表）

    def _switch_case(self, f, idx, span=32):
        """f 开头附近 `bl switch 辅助函数`，后面紧跟表：[项数][每项偏移/2]…，返回第 idx 项的代码地址"""
        helper = self._switch_helper()
        at, end, jumped = f, f + span, False
        while at < end:
            if self._bl_target(at) == helper:
                t = at + 4
                n = self.tgt[t - B]
                off = self.tgt[t - B + 1 + min(idx, n)]
                return t + 1 + off * 2 - 1
            hw = self.tgt[at - B] | self.tgt[at - B + 1] << 8
            if hw >> 11 == 0x1C and not jumped:          # 无条件 b：跟过去一次（有的固件把 switch 放在跳转之后）
                off = hw & 0x7FF
                if off & 0x400:
                    off -= 0x800
                at = at + 4 + off * 2
                end, jumped = at + span, True
                continue
            at += 2
        return None

    def _switch_helper(self):
        f = self.code(self.DISPATCH)[0]
        for k in range(0, 16, 2):
            t = self._bl_target(f + k)
            if t:
                return t

    def _first_bl(self, at, span=16):
        for k in range(0, span, 2):
            t = self._bl_target(at + k)
            if t:
                return t

    def type_handler(self, typ):
        case = self._switch_case(self.code(self.DISPATCH)[0], typ)
        return case and self._first_bl(case)

    def _r(self, a):
        """909 地址在参照固件里的位置（没有经由参照时就是它自己）"""
        return self.via.code(a)[0] if self.via else a

    def derived(self, a):
        rule, src = self.DERIVED[a]
        if rule == 'bl at, confirmed':
            t = self._bl_target(self.code(src)[0])
            cand, sc = self.find_code(self._r(a))
            return t if t is not None and t == cand and sc >= 0.6 else None
        if rule == 'fn case':
            h = self.type_handler(0x0A)
            return h and self._switch_case(h, 1)
        if rule == 'conn cmp1':
            h = self.type_handler(0x0E)
            if not h:
                return None
            for k in range(0, 40, 2):
                hw = self.tgt[h - B + k:h - B + k + 4]
                if hw[0:2] == b'\x01\x28' and hw[3] == 0xD1:
                    return h + k
            return None
        if rule == 'bl at':
            return self._bl_target(self.code(src)[0])
        if rule == 'first bl in':
            f = self.code(src)[0]
            for k in range(0, 16, 2):
                t = self._bl_target(f + k)
                if t:
                    return t
            return None
        if rule == 'bl after scan in':
            f, scan = self.code(src)[0], self.code(0x10172E4)[0]
            for k in range(0, 64, 2):
                if self._bl_target(f + k) == scan:
                    t = self._bl_target(f + k + 4)
                    break
            else:
                return None
            # 仿真确认它真的处理按键变化；不是的话（有的固件扫键后先调别的），在中断的其他调用里找唯一能处理的那个
            if self._handles_keys(t) is not False:
                return t
            others = [x for x in self._callees(f, 0x100) if x not in (scan, t)]
            hits = [x for x in sorted(others) if self._handles_keys(x)]
            return hits[0] if len(hits) == 1 else None
        if rule == 'vector of':
            isr = self.code(src)[0] | 1
            k = self.tgt.find(isr.to_bytes(4, 'little'), 0x10000, 0x10400)
            return k + B if k >= 0 and self.tgt.count(isr.to_bytes(4, 'little'), 0x10000, 0x10400) == 1 else None

    def _handles_keys(self, fn):
        """仿真：第 3 列第 2 行有一个待处理的按下（待处理变化置位、稳定状态为按下），调 fn 后变化被清掉 → True。
        需要的 RAM 地址翻不出来时返回 None（不做判断）。"""
        try:
            changed, stable = self.ram(0x20F74)[0], self.ram(0x20F5F)[0]
            mode, usb = self.ram(0x20B10)[0], self.ram(0x204CC)[0]
        except LookupError:
            return None
        from unicorn import Uc, UC_ARCH_ARM, UC_MODE_THUMB, UC_MODE_MCLASS, UcError
        from unicorn.arm_const import UC_ARM_REG_SP, UC_ARM_REG_LR
        mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
        mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
        mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, self.tgt)
        mu.mem_write(0x1000100, b'\x00\xbf' * 8)
        mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
        mu.mem_write(stable, b'\xff' * 0x15); mu.mem_write(stable + 3, bytes([0xFF & ~(1 << 2)]))
        mu.mem_write(changed + 3, bytes([1 << 2])); mu.mem_write(mode, b'\x06'); mu.mem_write(usb, b'\x02')
        mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, 0x1000101)
        try:
            mu.emu_start(fn | 1, 0x1000100, count=500000)
        except UcError:
            return False
        return bytes(mu.mem_read(changed + 3, 1))[0] == 0

    # 909 里谁调用了它（调用者函数, 在调用者里找多长）：直接找不到时，只在目标里这个调用者实际调用的函数中挑最像的
    CALLEE_OF = {
        0x1016EDC: (0x101E606, 0x100),   # 宏播放（定时器中断里调用）
        0x10195D4: (0x101E606, 0x100),   # 延时按键
        0x10172E4: (0x101E606, 0x40),    # 扫键
        0x1021918: (0x10226A6, 0x200),   # 进刷机模式（命令分发里调用）
    }

    def _callees(self, f, span):
        out = set()
        for k in range(0, span, 2):
            t = self._bl_target(f + k)
            if t and B + 0x10000 <= t < B + 0x33400:
                out.add(t)
        return out

    def callee(self, a):
        caller, span = self.CALLEE_OF[a]
        f = self.code(caller)[0]
        o = (self._r(a) & ~1) - B
        pat = self.rm[o:o + 48]
        scored = []
        for t in self._callees(f, span):
            seg = self.tm[t - B:t - B + 48]
            scored.append((sum(x == y for x, y in zip(seg, pat)) / len(pat), t))
        scored.sort(reverse=True)
        if scored and scored[0][0] >= 0.6 and (len(scored) == 1 or scored[0][0] - scored[1][0] >= 0.15):
            return scored[0][1], f'callee of {caller:#x} ({scored[0][0]:.2f})'
        return None, f'callee candidates {[(round(x, 2), hex(y)) for x, y in scored[:3]]}'

    def code(self, a):
        if a in self.code_map:
            return self.code_map[a], 'profile'
        why = ''
        if a in self.DERIVED:
            try:
                t = self.derived(a)
            except LookupError as e:
                t, why = None, str(e)
            if t is not None:
                return t, 'rule: ' + self.DERIVED[a][0]
            why = why or f'rule {self.DERIVED[a]} failed'
            if a not in self.CALLEE_OF and a not in self.STRUCT:
                raise LookupError(f'{a:#x}: {why}')
        thumb = a & 1
        t, sc = None, 0.0
        try:
            ra = self._r(a)
            t, sc = self.find_code(ra & ~1)
        except LookupError as e:
            why += f' not mapped in the reference ({e})'
        if t is not None and sc >= MIN_SCORE and a not in self.DERIVED:
            return t | thumb, f'{sc:.2f}'
        if a in self.STRUCT:
            try:
                t3 = self.structural(a)
            except LookupError as e:
                t3, why = None, why + f' struct: {e}'
            if t3 is not None:
                return t3 | thumb, 'struct: ' + self.STRUCT[a]
        if a in self.CALLEE_OF:
            try:
                t2, how = self.callee(a)
            except LookupError as e:
                t2, how = None, str(e)
            if t2 is not None:
                return t2 | thumb, how
            why += ' ' + how
        raise LookupError(f'{a:#x}: best match {t and hex(t)} score {sc:.2f} {why}')

    # 按字节找不到时（编译器不同、寄存器 / 指令顺序都变了）用的结构规则：只看中断表、调用顺序、常量这些不随编译变的东西
    STRUCT = {
        0x101E606: 'timer 2 vector',                 # 中断表 0x100F8 那一格
        0x101E610: 'first bl in ISR',                # 定时器中断里第一个调用：扫键
        0x10172E4: 'first bl in ISR',
        0x1016EDC: 'ISR call #6',                    # 定时器中断里最长一串连续调用的最后三个：宏播放、延时按键、发送
        0x10195D4: 'ISR call #7',
        0x1014ED6: 'ISR call #8',
        0x101E5DA: 'movs #0x7d ; lsls #3',           # 定时器周期 ×1000
        0x101731E: 'after busy checks',              # 扫键函数里最后一个忙标志判断之后
        0x10160E4: 'read-and-store shape',           # push {lr} ; bl 读开关 ; ldr r1,=当前模式 ; strb r0,[r1] ; pop {pc}
        0x1010558: 'caller of read-and-store',
        0x101055C: 'caller of read-and-store + 4',
        0x1018E36: 'switch with 19 cases',           # 按键动作分发（push {r0,r1,r4,lr} 开头、15–30 个分支的 switch）
        0x1021918: 'writes AA 55 AA 55',             # 进刷机模式：往引导区写 AA 55 AA 55
        0x10226A6: 'calls version reply',            # 命令分发：调用 0x80 版本应答（movs #版本号 ; strb [缓冲,#1]）的函数
        0x1017AAC: 'notify shape',
        0x1022852: 'unknown command (emulated)',     # 命令分发里未知命令清忙标志的地方                   # 调用最多、判断 ==6 / ==4、写 5 的那个函数
    }

    def _func_start(self, at, limit=0x400):
        for k in range(at, at - limit, -2):
            if self.tgt[k - B + 1] == 0xB5:
                return k
        raise LookupError(f'no push before {at:#x}')

    def _hw(self, at):
        return self.tgt[at - B] | self.tgt[at - B + 1] << 8

    def _isr_calls(self):
        """定时器中断里的调用：第一个是扫键（返回调用点和目标）；连续调用最长的那一串，最后三个是宏播放、延时按键、发送
        （909：扫键、处理按键、4 个空函数、宏、延时、发送；有的固件少了空函数，或者处理按键之后插了别的判断）"""
        isr = self.code(0x101E606)[0]
        sites = [isr + k for k in range(0, 0x100, 2) if self._bl_target(isr + k)]
        def looks_like_scan(f):          # 开头至少 4 个不同的 `ldr rX,=忙标志 ; ldrb rY,[rX]`
            seen = set()
            for k in range(0, 0x40, 2):
                hw = self._hw(f + k)
                v = self._lit(self.tgt, f + k) if hw >> 11 == 0x09 else None
                if v is not None and RAM[0] <= v < RAM[1]:
                    rx = hw >> 8 & 7
                    if any(self._hw(f + k + d) & 0xFFF8 == 0x7800 | rx << 3 for d in (2, 4, 6)):
                        seen.add(v)
            return len(seen) >= 4
        # 扫键 = 中断里第一个“开头连续检查好几个忙标志”的调用（有的固件在它前面先调了别的）
        sites = sites[next((i for i, x in enumerate(sites) if looks_like_scan(self._bl_target(x))), len(sites)):]
        if not sites:
            raise LookupError('no scan-like call in ISR')
        runs, cur = [], [sites[0]]
        for x in sites[1:]:
            if x == cur[-1] + 4:
                cur.append(x)
            else:
                runs.append(cur)
                cur = [x]
        runs.append(cur)
        best = max(runs, key=len)
        if len(best) < 5:
            raise LookupError(f'ISR call run too short ({len(best)})')
        scan = self._bl_target(sites[0])
        return sites[0], scan, [self._bl_target(x) for x in best[-3:]]

    def _find_all(self, pred, lo=0x1010000, hi=None):
        hi = hi or self.cave - 0x40
        return [a for a in range(lo, hi, 2) if pred(a)]

    def _one(self, found, what):
        if len(found) != 1:
            raise LookupError(f'{what}: {len(found)} candidates {[hex(x) for x in found[:4]]}')
        return found[0]

    def structural(self, a):
        rule = self.STRUCT[a]
        if rule == 'timer 2 vector':
            return int.from_bytes(self.tgt[0x100F8:0x100FC], 'little') & ~1
        if rule == 'first bl in ISR':
            site, scan, _ = self._isr_calls()
            return site if a == 0x101E610 else scan
        if rule.startswith('ISR call #'):
            return self._isr_calls()[2][int(rule[-1]) - 6]
        if rule == 'movs #0x7d ; lsls #3':
            # lsls r1,r1,#3，前面两句内有 movs r1,#0x7d，再往前 16 字节内取过 1000000（时钟 / 1e6）
            return self._one(self._find_all(lambda x: self._hw(x) == 0x00C9 and any(
                self._hw(x - k) == 0x217D for k in (2, 4)) and any(
                self._hw(x - k) >> 11 == 0x09 and self._lit(self.tgt, x - k) == 1_000_000 for k in range(2, 18, 2))), rule)
        if rule == 'after busy checks':
            f = self.code(0x10172E4)[0]
            cand = None
            for k in range(0, 0x50, 2):
                hw = self._hw(f + k)
                if hw >> 8 == 0xD1:
                    cand = f + k + 2
                elif hw >> 11 == 0x09:
                    v = self._lit(self.tgt, f + k)
                    if not (RAM[0] <= v < RAM[1]):
                        break
            if cand is None:
                raise LookupError('no busy check')
            return cand
        if rule == 'read-and-store shape':
            return self._one(self._find_all(lambda x: self._hw(x) == 0xB500 and self._bl_target(x + 2)
                                            and self._hw(x + 6) >> 8 == 0x49 and self._hw(x + 8) == 0x7008
                                            and self._hw(x + 10) == 0xBD00), rule)
        if rule.startswith('caller of read-and-store'):
            f = self.structural(0x10160E4)
            site = self._one(self._find_all(lambda x: self._bl_target(x) == f), 'caller of read-and-store')
            return site + (4 if a == 0x101055C else 0)
        if rule == 'switch with 19 cases':
            def ok(x):
                if not self._bl_target(x) or not 15 <= self.tgt[x + 4 - B] <= 30:    # 909 是 19 种动作，带屏幕的 20 种
                    return False
                try:
                    return self._hw(self._func_start(x, 0x10)) == 0xB513     # push {r0, r1, r4, lr}
                except LookupError:
                    return False
            return self._one([self._func_start(x, 0x10) for x in self._find_all(ok)], rule)
        if rule == 'writes AA 55 AA 55':
            sites = self._find_all(lambda x: self._hw(x) & 0xF8FF == 0x20AA and any(
                self._hw(x + k) & 0xF8FF == 0x2055 for k in range(2, 12, 2)))
            cands = sorted({self._func_start(x) for x in sites})
            if len(cands) > 1:            # 有的固件别处也写 AA 55（比如别的标志页）：只要命令分发里调用的那个
                disp = self.code(0x10226A6)[0]
                cands = [c for c in cands if any(self._bl_target(y) == c for y in range(disp, disp + 0x400, 2))]
            return self._one(cands, rule)
        if rule == 'calls version reply':
            lo, hi = self.version_digits
            def is_reply(x):                       # movs rA,#lo ; … strb rA,[rB,#1] ; movs rC,#hi ; strb rC,[rB,#2]
                hw = self._hw(x)
                if hw & 0xF8FF != 0x2000 | lo:
                    return False
                ra = hw >> 8 & 7
                for k in range(2, 8, 2):
                    h2 = self._hw(x + k)
                    if h2 & 0xFFC7 == 0x7040 | ra:
                        rb = h2 >> 3 & 7
                        m, st = self._hw(x + k + 2), self._hw(x + k + 4)
                        return m & 0xF8FF == 0x2000 | hi and st == 0x7080 | rb << 3 | (m >> 8 & 7)
                return False
            callers = lambda f: self._find_all(lambda y: self._bl_target(y) == f)
            hits = self._find_all(is_reply)
            starts = {next((x - d for d in range(0, 8, 2) if callers(x - d)), None) for x in hits} - {None}
            handler = self._one(sorted(starts), 'version reply')
            site = self._one(callers(handler), 'caller of version reply')
            return self._func_start(site)
        if rule == 'unknown command (emulated)':
            form, at = find_cmd_default(self)
            if form == 'jump':                       # 第二代：`strb ; b 收尾`，改挂到适配段（main 里装）
                self.cmd_default_jump = at
                return self.cave + CMD_ADAPTER
            return at
        if rule == 'notify shape':
            counts = collections.Counter(t for x in range(0x1010000, self.cave - 0x40, 2) if (t := self._bl_target(x)))
            def shape(f):                          # 开头判断“有线（==6）”和“2.4G 已连上（==4）”
                body = [self._hw(f + k) for k in range(0, 0x30, 2)]
                return any(h & 0xF8FF == 0x2806 for h in body) and any(h & 0xF8FF == 0x2804 for h in body)
            return self._one([f for f, n in counts.items() if n >= 10 and shape(f)], rule)

    def _lit(self, img, at):
        k = at - B
        if (img[k + 1] & 0xF8) != 0x48:
            return None
        la = ((at + 4) & ~3) + img[k] * 4
        return int.from_bytes(img[la - B:la - B + 4], 'little')

    def _ram_votes(self, v):
        votes = collections.Counter()
        refs = [k + B for k in range(0x10000, 0x33000, 2)
                if (self.ref[k + 1] & 0xF8) == 0x48 and self._lit(self.ref, k + B) == v]
        for at in refs[:16]:
            t, sc = self.find_code(at, 24, 24)
            if t is not None and sc >= 0.7:
                w = self._lit(self.tgt, t)
                if w is not None:
                    votes[w] += 1
        return votes

    def ram(self, v):
        if v in self.ram_map:
            return self.ram_map[v], 'profile'
        rv = self.via.ram(v)[0] if self.via else v     # 在参照固件里的地址
        votes = self._ram_votes(rv)
        if votes:
            w, n = votes.most_common(1)[0]
            if n >= 2 or len(votes) == 1:
                self.ram_map[v] = w
                return w, f'{n} votes'
        # 没有直接引用：用最近的、有票的地址的平移量
        for d in range(1, 0x40):
            for u in (rv - d, rv + d):
                vs = self._ram_votes(u)
                if vs and vs.most_common(1)[0][1] >= 2:
                    w = vs.most_common(1)[0][0] + (rv - u)
                    self.ram_map[v] = w
                    return w, f'shift of {u:#x}'
        if v in self.SCAN_ARRAYS:
            w = self.scan_arrays() + self.SCAN_ARRAYS[v]
            self.ram_map[v] = w
            return w, 'scan arrays (emulated)'
        raise LookupError(f'RAM {v:#x}: no reference found')

    # 扫键用的 4 个按列数组（每个 0x15 字节）：去抖计数、原始读数、稳定状态、待处理变化。
    # 909 和第二代开发包里是同一个结构，相对位置固定，所以只要找到“原始读数”
    SCAN_ARRAYS = {0x20F20: -0x2A, 0x20F4A: 0, 0x20F5F: 0x15, 0x20F74: 0x2A}

    def scan_arrays(self):
        """仿真扫一次键（RAM 全 0、所有键松开）：每列把读数写进“原始读数”[列]，写入的是一段连续地址。返回它的起点。"""
        if getattr(self, '_raw', None):
            return self._raw
        import struct
        from unicorn import Uc, UC_ARCH_ARM, UC_MODE_THUMB, UC_MODE_MCLASS, UC_HOOK_MEM_WRITE
        from unicorn.arm_const import UC_ARM_REG_SP, UC_ARM_REG_LR
        scan = self.code(0x10172E4)[0]
        mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
        mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
        mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, self.tgt)
        mu.mem_write(0x1000100, b'\x00\xbf' * 8)
        mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
        mu.mem_write(0xF873C, struct.pack('<H', 0xFFEF)); mu.mem_write(0xF873E, struct.pack('<H', 0xFFFF))
        writes = []
        mu.hook_add(UC_HOOK_MEM_WRITE, lambda uc, acc, addr, size, val, _: writes.append((addr, val))
                    if RAM[0] <= addr < RAM[1] and size == 1 else None)
        mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, 0x1000101)
        mu.emu_start(scan | 1, 0x1000100, count=200000)
        reads = [(a, v) for a, v in writes if v & 0xC0 == 0xC0]      # 读数高两位恒为 1
        addrs = sorted({a for a, _ in reads})
        runs, cur = [], [addrs[0]] if addrs else []
        for a in addrs[1:]:
            if a == cur[-1] + 1:
                cur.append(a)
            else:
                runs.append(cur); cur = [a]
        runs.append(cur)
        best = max(runs, key=len)
        if not 12 <= len(best) <= 0x15:
            raise LookupError(f'scan raw-reading array not found (longest run {len(best)})')
        self._raw = best[0]
        return self._raw

    def __call__(self, v, where):
        try:
            if CAVES[0] <= v < CAVES[1]:
                t, how = v - CAVES[0] + self.cave, 'cave'
            elif CODE[0] <= v < CODE[1]:
                t, how = self.code(v)
            elif RAM[0] <= v < RAM[1]:
                t, how = self.ram(v)
            else:
                return v
        except LookupError as e:
            self.failed.append(f'{where}: {e}')
            return v
        self.log.append((where, v, t, how))
        return t


def load_source(name, tr, profile, skip_lines=()):
    """读出脚本，把里面的 909 地址翻译成目标地址，字符串按配置替换"""
    path = os.path.join(T, name + '.py')
    tree = ast.parse(open(path, encoding='utf-8').read(), path)
    strs = profile.get('strings', {})
    ints = {int(k, 16): int(v, 16) for k, v in profile.get('ints', {}).get(name, {}).items()}

    class X(ast.NodeTransformer):
        def visit_Constant(self, node):
            if isinstance(node.value, bool):
                return node
            if isinstance(node.value, int):
                if node.value in ints:
                    return ast.copy_location(ast.Constant(ints[node.value]), node)
                return ast.copy_location(ast.Constant(tr(node.value, f'{name}:{node.lineno}')), node)
            if isinstance(node.value, str) and node.value in strs:
                return ast.copy_location(ast.Constant(strs[node.value]), node)
            return node
    tree = ast.fix_missing_locations(X().visit(tree))
    return compile(tree, path, 'exec')


def load_module(name, tr, profile):
    mod = types.ModuleType(name)
    mod.__file__ = os.path.join(T, name + '.py')
    sys.modules[name] = mod
    exec(load_source(name, tr, profile), mod.__dict__)
    return mod


def run_emu(name, args, tr, profile):
    code = load_source(name, tr, profile)
    out = io.StringIO()
    old = sys.argv
    sys.argv = [name + '.py'] + list(args)
    rc = 0
    try:
        with contextlib.redirect_stdout(out):
            exec(code, {'__name__': '__main__', '__file__': os.path.join(T, name + '.py')})
    except SystemExit as e:
        rc = e.code or 0
    finally:
        sys.argv = old
    text = out.getvalue()
    bad = [line for line in text.splitlines() if line.startswith('BAD')]
    return rc == 0 and not bad, text


def switch_decoder(table, gpio, hw_fn_addr):
    """按型号的三模开关解码生成 HW_FN：table 的键是 'b3b4'（GPIO 0xF873C 第 3、4 位），值是模式 5/6/7。只动 r0、r3。"""
    a = Asm(hw_fn_addr)
    a.ldr_lit(3, gpio)
    a.ldrh(3, 3)
    a.lsls(3, 3, 27)            # bit4 → bit31，bit3 → bit30
    a.lsrs(3, 3, 30)            # r3 = bit4 << 1 | bit3
    for k, mode in sorted(table.items()):
        idx = int(k[1]) << 1 | int(k[0])
        a.movs(0, mode)
        a.cmp(3, idx)
        a.beq('done')
    a.movs(0, table.get('default', 6))
    a.label('done')
    a.bx_lr()
    return a.assemble()


def check_switch(stock, patched, read_stock, read_new, gpio, cfg_bt):
    """补丁后（切换方式 = 只用开关）读开关的结果，4 种引脚组合下都必须和原厂一样"""
    import struct
    from unicorn import Uc, UC_ARCH_ARM, UC_MODE_THUMB, UC_MODE_MCLASS
    from unicorn.arm_const import UC_ARM_REG_SP, UC_ARM_REG_LR, UC_ARM_REG_R0
    res = []
    for bits in range(4):
        out = []
        for img, fn in ((stock, read_stock), (patched, read_new)):
            mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
            mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
            mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, img)
            mu.mem_write(0x1000100, b'\x00\xbf' * 8)
            mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
            mu.mem_write(cfg_bt, b'\x02')
            mu.mem_write(gpio, struct.pack('<H', 0xFFE7 | (bits & 1) << 3 | (bits >> 1) << 4))
            mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, 0x1000101)
            mu.emu_start(fn | 1, 0x1000100, count=10000)
            out.append(mu.reg_read(UC_ARM_REG_R0))
        res.append((f'bit3={bits & 1} bit4={bits >> 1}', out[0], out[1]))
    return all(a == b for _, a, b in res), res


def modesrc_reply_only(ms, img, read_mode):
    """移植版的三模补丁：只把命令分发默认分支接到 0x3A 处理（版本号、扫键计数靠它回给驱动），
    不改读开关、不改连接键、不加快捷键：开关和模式行为和原厂完全一样。
    0x3A 应答要报开关位置时，HW_FN 直接调用原厂的读开关函数（蓝牙通道 0–4 记成 7），不自己解码引脚。"""
    from thumbasm import bl_bytes
    o = lambda x: x - B
    cur = bytes(img[o(ms.CMD_DEFAULT):o(ms.CMD_DEFAULT) + 4])
    assert cur[0:2] == b'\x00\x20' and (cur[3] & 0xF8) == 0x48, f'command default branch: {cur.hex()}'
    img[o(ms.CMD_DEFAULT):o(ms.CMD_DEFAULT) + 4] = bl_bytes(ms.CMD_DEFAULT, ms.CAVE_C)
    a = Asm(ms.HW_FN)
    a.push([1, 2], lr=True)
    a.bl(read_mode)
    a.cmp(0, 4)
    a.bhi('done')
    a.movs(0, ms.M_BT)
    a.label('done')
    a.pop([1, 2], pc=True)
    hw = a.assemble()
    for addr, code, nxt in ((ms.HW_FN, hw, ms.CAVE_A), (ms.CAVE_C, ms.cave_c(1), ms.CAVE_END)):
        assert addr + len(code) <= nxt, f'cave {addr:#x} too big'
        assert not any(img[o(addr):o(addr) + len(code)]), f'cave {addr:#x} not empty'
        img[o(addr):o(addr) + len(code)] = code
    return img


def install_cmd_adapter(img, tr, site, busy):
    """有的固件（第二代开发包）命令分发是跳转表，未知命令走的默认分支是 `strb r1,[r4]`（r1 = 0，r4 = 忙标志）
    + `b 收尾`，收尾是 `pop {…, pc}`。把这 4 字节换成 bl 到适配段，适配段照 909 的样子写：
        movs r0,#0 ; ldr r1,=忙标志 ; strb r0,[r1] ; pop {…, pc}（收尾那句）
    这样后面的补丁把适配段开头 4 字节当成 909 的默认分支来改，行为和原厂一样：清忙标志、返回。"""
    from thumbasm import bl_bytes
    o = lambda x: x - B
    cur = bytes(img[o(site):o(site) + 4])
    hw0, hw1 = cur[0] | cur[1] << 8, cur[2] | cur[3] << 8
    assert hw0 >> 11 == 0x0E, f'default branch does not start with strb: {cur.hex()}'
    assert hw1 >> 11 == 0x1C, f'default branch is not followed by b: {cur.hex()}'
    off = hw1 & 0x7FF
    off -= 0x800 if off & 0x400 else 0
    tail = site + 2 + 4 + off * 2
    pop = img[o(tail)] | img[o(tail) + 1] << 8
    assert pop >> 8 == 0xBD, f'branch target {tail:#x} is not pop {{…, pc}}: {pop:#06x}'
    at = tr.cave + CMD_ADAPTER
    a = Asm(at)
    a.movs(0, 0)
    a.ldr_lit(1, busy)
    a.strb(0, 1)
    a.raw(pop)
    code = a.assemble()
    assert not any(img[o(at):o(at) + len(code)]), 'adapter cave not empty'
    img[o(at):o(at) + len(code)] = code
    img[o(site):o(site) + 4] = bl_bytes(site, at)
    return img


def check_hw_fn(patched, hw_fn, stock, read_mode, cfg_bt, trials=64):
    """HW_FN（调原厂读开关）和原厂读开关在随机 GPIO 输入下结果一致（蓝牙通道记成 7）"""
    import random
    from unicorn import Uc, UC_ARCH_ARM, UC_MODE_THUMB, UC_MODE_MCLASS
    from unicorn.arm_const import UC_ARM_REG_SP, UC_ARM_REG_LR, UC_ARM_REG_R0
    rnd = random.Random(1)
    bad, seen = 0, set()
    for _ in range(trials):
        gpio = bytes(rnd.getrandbits(8) for _ in range(0x100))
        out = []
        for img, fn in ((stock, read_mode), (patched, hw_fn)):
            mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
            mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
            mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, img)
            mu.mem_write(0x1000100, b'\x00\xbf' * 8)
            mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
            mu.mem_write(cfg_bt, b'\x02'); mu.mem_write(0xF8700, gpio)
            mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, 0x1000101)
            mu.emu_start(fn | 1, 0x1000100, count=10000)
            out.append(mu.reg_read(UC_ARM_REG_R0))
        want = 7 if out[0] <= 4 else out[0]
        seen.add(want)
        bad += out[1] != want
    return bad == 0, sorted(seen)


def via_translator(ref, stock, profile, stock_path):
    """经由参照移植：909 → 参照固件（它的型号配置里人工确认过的对应关系）→ 目标固件（按参照固件的字节找）。
    用于和 909 差得太远、但和某个已移植固件很像的一组固件（第二代开发包）。"""
    vp = json.load(open(os.path.join(T, 'profiles', profile['via'] + '.json')))
    path = next(p for p in (os.path.join(os.path.dirname(os.path.abspath(stock_path)), vp['stock'] + '.raw'),
                            os.path.join(os.path.dirname(T), 'firmware', 'stock', vp['stock'] + '.raw'))
                if os.path.exists(p))
    vimg = open(path, 'rb').read()
    assert hashlib.sha256(vimg).hexdigest() == vp['stock_sha256'], 'reference stock image does not match its profile'
    tr = Translator(vimg, stock, profile)
    tr.via = Translator(ref, vimg, vp)
    if 'cmd_default_jump' in vp and 'cmd_default_jump' not in profile:
        form, at = find_cmd_default(tr)
        assert form == 'jump', 'reference uses the jump form but the target does not'
        profile['cmd_default_jump'] = hex(at)
        tr.code_map.setdefault(CMD_DEFAULT, tr.cave + CMD_ADAPTER)
    return tr


def find_cmd_default(tr):
    """仿真找命令分发的“未知命令”分支：发一个校验正确的未知命令 0x3A，最后一次往忙标志写 0 的那条指令就是它。
    忙标志 = 分发函数一开始写 1 的那个字节。"""
    from unicorn import Uc, UC_ARCH_ARM, UC_MODE_THUMB, UC_MODE_MCLASS, UC_HOOK_MEM_WRITE
    from unicorn.arm_const import UC_ARM_REG_SP, UC_ARM_REG_LR, UC_ARM_REG_PC
    disp, buf = tr.code(0x10226A6)[0], tr.ram(0x21ADC)[0]
    mu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    mu.mem_map(0x0, 0x10000); mu.mem_write(0, b'\x70\x47' * 0x8000)
    mu.mem_map(0x1000000, 0x50000); mu.mem_write(B, tr.tgt)
    mu.mem_write(0x1000100, b'\x00\xbf' * 8)
    mu.mem_map(0x20000, 0x10000); mu.mem_map(0xF0000, 0x10000)
    pkt = bytearray(64); pkt[0] = 0x3A; pkt[7] = (0xFF - 0x3A) & 0xFF
    mu.mem_write(buf, bytes(pkt))
    writes = []
    mu.hook_add(UC_HOOK_MEM_WRITE, lambda uc, acc, addr, size, val, _: writes.append(
        (uc.reg_read(UC_ARM_REG_PC), addr, size, val)) if RAM[0] <= addr < RAM[1] else None)
    mu.reg_write(UC_ARM_REG_SP, 0x2F000); mu.reg_write(UC_ARM_REG_LR, 0x1000101)
    mu.emu_start(disp | 1, 0x1000100, count=20000)
    busy = next(a for _, a, n, v in writes if n == 1 and v == 1)
    pc = [p for p, a, n, v in writes if a == busy and v == 0][-1]
    hw = tr._hw(pc)
    if hw >> 11 == 0x0E and tr._hw(pc + 2) >> 11 == 0x1C:     # strb ; b 收尾（第二代）
        return 'jump', pc
    if tr._hw(pc - 4) >> 8 == 0x20 and tr._hw(pc - 2) >> 11 == 0x09:   # movs r0,#0 ; ldr r1,=忙标志 ; strb（909 形式）
        return '909', pc - 4
    raise LookupError(f'unknown-command branch at {pc:#x} has an unexpected form ({hw:#06x})')


def autofill(profile, tr, stock_path):
    """型号配置里没写的，从固件本身推出来"""
    import re
    strs = profile.setdefault('strings', {})
    ints = profile.setdefault('ints', {})
    strs[REF_SHA] = profile['stock_sha256']
    # 旧款主板专用的常量：SoC 移植时原样保留（patch_version / emu_version 里另一个分支用的）
    for mod, keys in (('patch_version', ('0x101F700', '0x101F7C0', '0x101F800', '0x101F840')),
                      ('emu_version', ('0x101940E', '0x1011FD6', '0x20F64', '0x200EC'))):
        ints.setdefault(mod, {}).update({k: k for k in keys if k not in ints.get(mod, {})})
    # Fn 处理开头那句 `ldr r0,=键状态 ; ldrb r0,[r0]` 的原始字节（PC 相对偏移随固件变）
    # 寄存器可能不同（第二代：ldr r0,=… ; ldrb r2,[r0]，“是否按下”在 r1），所以只要求 `ldr rA,[pc] ; ldrb rB,[rA]`，
    # “是否按下”的寄存器取后面第一句 `lsls rX, rP, #1` 的 rP
    fn = tr.code(0x10183E2)[0]
    b = tr.tgt[fn - B:fn - B + 4]
    ra = b[1] & 7
    assert b[1] & 0xF8 == 0x48 and b[3] == 0x78 and (b[2] >> 3) & 7 == ra and b[2] >> 6 == 0, \
        f'Fn handler does not start with ldr rA,[pc]; ldrb rB,[rA]: {b.hex()}'
    strs.setdefault('de480078', b.hex())
    for k in range(4, 20, 2):
        hw = tr.tgt[fn - B + k] | tr.tgt[fn - B + k + 1] << 8
        if hw >> 6 == 0x01:               # lsls rd, rm, #1
            profile.setdefault('_fn_pressed', hw >> 3 & 7)
            break
    assert '_fn_pressed' in profile, 'cannot find which register holds "pressed" in the Fn handler'
    # 扫键计数挂点（真正扫键的第一句）原来的 4 字节
    sh = tr.code(0x101731E)[0]
    strs.setdefault('002500bf', tr.tgt[sh - B:sh - B + 4].hex())
    # 0x80 应答里的固件版本（909 是 1.09 → 80 09 01）
    m = re.search(r'_v(\d)(\d\d)', profile.get('stock', '') or os.path.basename(stock_path))
    if m:
        strs.setdefault('800901', f'80{m.group(2)}0{m.group(1)}')
    # 扫键前检查的忙标志：扫键函数开头连续加载的 RAM 地址
    scan = tr.code(0x10172E4)[0]
    flags = []
    for k in range(0, 0x60, 2):
        at = scan + k
        if (tr.tgt[at - B + 1] & 0xF8) == 0x48:
            v = tr._lit(tr.tgt, at)
            if not (RAM[0] <= v < RAM[1]):
                break
            flags.append(v)
    if flags:
        ints.setdefault('emu_soc_scanstat', {}).setdefault('0x2047F', hex(max(flags) + 1))
        profile['_busy_flags'] = [hex(x) for x in sorted(flags)]
        # 保存标志（909 0x20478）就是第一个忙标志：存 Flash 时也不扫键。翻出来的不是它就说明翻错了
        dirty = tr.ram(0x20478)[0]
        if dirty != min(flags):
            tr.failed.append(f'save flag {dirty:#x} is not the first busy flag {min(flags):#x}')


def main():
    args = [x for x in sys.argv[1:] if x != '-v']
    verbose = '-v' in sys.argv
    profile = json.load(open(args[0]))
    ref = open(REF, 'rb').read()
    assert hashlib.sha256(ref).hexdigest() == REF_SHA
    stock = open(args[1], 'rb').read()
    assert hashlib.sha256(stock).hexdigest() == profile['stock_sha256'], 'stock image does not match the profile'
    assert len(stock) == len(ref) and stock[:0x3400] == ref[:0x3400], 'not the same chip / bootloader as 909'
    if 'via' in profile:
        tr = via_translator(ref, stock, profile, args[1])
    else:
        tr = Translator(ref, stock, profile)
    import re
    m = re.search(r'_v(\d)(\d\d)', profile.get('stock', '') or os.path.basename(args[1]))
    if m:
        tr.version_digits = (int(m.group(2), 16), int(m.group(1), 16))   # 0x80 应答里按十六进制写：v1.10 → 0x10, 0x01
    autofill(profile, tr, args[1])

    # 补丁模块（翻译后装进 sys.modules，互相 import 时拿到的也是翻译后的）
    bd = load_module('patch_soc_backdoor', tr, profile)
    ms = load_module('patch_soc_modesrc', tr, profile)
    ss = load_module('patch_soc_scanstat', tr, profile)
    fs = load_module('patch_soc_fastscan', tr, profile)
    fn = load_module('patch_soc_fnnotify', tr, profile)
    pv = load_module('patch_version', tr, profile)
    fn.PRESSED = profile['_fn_pressed']
    if 'switch_decode' in profile:
        ms.hw_fn = lambda: switch_decoder(profile['switch_decode'], ms.GPIO_IN, ms.HW_FN)
    if 'fn_tables' in profile:
        ms.FN_TABLES = tuple(int(x, 16) for x in profile['fn_tables'])
    if tr.failed:
        print('\n'.join('UNMAPPED ' + f for f in tr.failed))
        raise SystemExit('some addresses could not be translated')

    steps = {}
    img = bd.apply(bytearray(stock))
    jump = profile.get('cmd_default_jump') or (getattr(tr, 'cmd_default_jump', None) and hex(tr.cmd_default_jump))
    if jump:
        img = install_cmd_adapter(img, tr, int(jump, 16), ms.BUSY)
    steps['s1'] = bytes(img)
    ms.BACKDOOR_SHA = hashlib.sha256(img).hexdigest()[:16]
    reply_only = profile.get('modesrc', 'reply-only') == 'reply-only'
    if reply_only:
        img = modesrc_reply_only(ms, img, tr.code(0x1015232)[0])
    else:
        img = ms.apply(img, profile.get('default_source', 'switch'))
    steps['s2'] = bytes(img)
    img = ss.apply(img); steps['s3'] = bytes(img)
    img = fs.apply(img); steps['s4'] = bytes(img)
    img, _ = fn.apply(img); steps['s5'] = bytes(img)
    img, _ = pv.apply(img, 'soc', profile['version']); steps['soc'] = bytes(img)

    # 翻译表
    seen = set()
    print('translations (909 -> target):')
    for where, v, t, how in tr.log:
        if (v, t) in seen and not verbose:
            continue
        seen.add((v, t))
        print(f'  {v:#09x} -> {t:#09x}  [{how}]  {where}')

    d = profile.get('_scratch', os.path.dirname(os.path.abspath(args[2])))
    paths = {}
    for k, data in steps.items():
        paths[k] = os.path.join(d, f'port_{k}.raw')
        open(paths[k], 'wb').write(data)
    paths['stock'] = args[1]

    emus = [('emu_soc_backdoor', [paths['soc']]),
            ('emu_soc_backdoor', [paths['s1']]),          # 只加救砖入口的那一版（社区测试第 2 阶段刷的）
            ('emu_soc_scanstat', [paths['soc']] + (['--flags=' + ','.join(profile['_busy_flags'])]
                                                    if '_busy_flags' in profile else [])),
            ('emu_soc_fastscan', [paths['s4'], paths['s3']]),
            ('emu_soc_fnnotify', [paths['soc'], paths['s4']]),
            ('emu_version', ['soc', paths['soc'], paths['s5'], str(profile['version'])])]
    if profile.get('run_modesrc_emu', True) and not reply_only:
        emus.insert(1, ('emu_soc_modesrc', [paths['soc'], profile.get('default_source', 'switch')]))
    if reply_only:
        ok, modes = check_hw_fn(steps['soc'], ms.HW_FN, stock, tr.code(0x1015232)[0], ms.CFG + ms.BT_CH)
        print(f'== switch read via stock function: {"PASS" if ok else "FAIL"}  modes seen {modes}')
    else:
        ok, res = check_switch(stock, steps['soc'], tr.code(0x1015232)[0], tr.code(0x1015232)[0], ms.GPIO_IN, ms.CFG + ms.BT_CH)
        print(f'== switch decode vs stock: {"PASS" if ok else "FAIL"}  ' + '; '.join(f'{k}: {a}/{b}' for k, a, b in res))
    all_ok = ok
    # 救砖入口认矩阵第 0 列第 0 行：默认键位表（和 909 一样在 0x3FF00）第 0 格必须是 Esc
    esc = stock[0x3FF00:0x3FF04] == bytes([0, 0, 0x29, 0])
    print(f'== Esc at matrix slot 0: {"PASS" if esc else "FAIL"}  ({stock[0x3FF00:0x3FF04].hex()})')
    all_ok &= esc
    for name, a in emus:
        ok, text = run_emu(name, a, tr, profile)
        all_ok &= ok
        print(f'== {name}: {"PASS" if ok else "FAIL"}')
        if verbose or not ok:
            print(text)
    if tr.failed:
        print('\n'.join('UNMAPPED ' + f for f in tr.failed))
        all_ok = False
    open(args[2], 'wb').write(img)
    print('output', args[2], hashlib.sha256(img).hexdigest())
    print('ALL PASS' if all_ok else 'SOME CHECKS FAILED')
    sys.exit(0 if all_ok else 1)


if __name__ == '__main__':
    main()
