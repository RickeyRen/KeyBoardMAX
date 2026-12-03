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
        self.cave = self._cave_base(tgt, profile)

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

    def _switch_case(self, f, idx, span=24):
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

    def derived(self, a):
        rule, src = self.DERIVED[a]
        if rule == 'bl at, confirmed':
            t = self._bl_target(self.code(src)[0])
            cand, sc = self.find_code(a)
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
                    return self._bl_target(f + k + 4)
            return None
        if rule == 'vector of':
            isr = self.code(src)[0] | 1
            k = self.tgt.find(isr.to_bytes(4, 'little'), 0x10000, 0x10400)
            return k + B if k >= 0 and self.tgt.count(isr.to_bytes(4, 'little'), 0x10000, 0x10400) == 1 else None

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
        o = a - B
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
            if a not in self.CALLEE_OF:
                raise LookupError(f'{a:#x}: {why}')
        thumb = a & 1
        t, sc = self.find_code(a & ~1)
        if t is not None and sc >= MIN_SCORE and a not in self.DERIVED:
            return t | thumb, f'{sc:.2f}'
        if a in self.CALLEE_OF:
            try:
                t2, how = self.callee(a)
            except LookupError as e:
                t2, how = None, str(e)
            if t2 is not None:
                return t2 | thumb, how
            why += ' ' + how
        raise LookupError(f'{a:#x}: best match {t and hex(t)} score {sc:.2f} {why}')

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
        votes = self._ram_votes(v)
        if votes:
            w, n = votes.most_common(1)[0]
            if n >= 2 or len(votes) == 1:
                self.ram_map[v] = w
                return w, f'{n} votes'
        # 没有直接引用：用最近的、有票的地址的平移量
        for d in range(1, 0x40):
            for u in (v - d, v + d):
                vs = self._ram_votes(u)
                if vs and vs.most_common(1)[0][1] >= 2:
                    w = vs.most_common(1)[0][0] + (v - u)
                    self.ram_map[v] = w
                    return w, f'shift of {u:#x}'
        raise LookupError(f'RAM {v:#x}: no reference found')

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
    fn = tr.code(0x10183E2)[0]
    b = tr.tgt[fn - B:fn - B + 4]
    assert b[1] == 0x48 and b[2:4] == b'\x00\x78', f'Fn handler does not start with ldr r0,[pc]; ldrb r0,[r0]: {b.hex()}'
    strs.setdefault('de480078', b.hex())
    # 0x80 应答里的固件版本（909 是 1.09 → 80 09 01）
    m = re.search(r'_v(\d)(\d\d)', profile.get('stock', '') or os.path.basename(stock_path))
    if m:
        strs.setdefault('800901', f'80{m.group(2)}0{m.group(1)}')
    # 扫键前检查的忙标志：扫键函数开头连续加载的 RAM 地址
    scan = tr.code(0x10172E4)[0]
    flags = []
    for k in range(0, 0x40, 2):
        at = scan + k
        if (tr.tgt[at - B + 1] & 0xF8) == 0x48:
            v = tr._lit(tr.tgt, at)
            if not (RAM[0] <= v < RAM[1]):
                break
            flags.append(v)
    if flags:
        ints.setdefault('emu_soc_scanstat', {}).setdefault('0x2047F', hex(max(flags) + 1))
        profile['_busy_flags'] = [hex(x) for x in sorted(flags)]


def main():
    args = [x for x in sys.argv[1:] if x != '-v']
    verbose = '-v' in sys.argv
    profile = json.load(open(args[0]))
    ref = open(REF, 'rb').read()
    assert hashlib.sha256(ref).hexdigest() == REF_SHA
    stock = open(args[1], 'rb').read()
    assert hashlib.sha256(stock).hexdigest() == profile['stock_sha256'], 'stock image does not match the profile'
    assert len(stock) == len(ref) and stock[:0x3400] == ref[:0x3400], 'not the same chip / bootloader as 909'
    tr = Translator(ref, stock, profile)
    autofill(profile, tr, args[1])

    # 补丁模块（翻译后装进 sys.modules，互相 import 时拿到的也是翻译后的）
    bd = load_module('patch_soc_backdoor', tr, profile)
    ms = load_module('patch_soc_modesrc', tr, profile)
    ss = load_module('patch_soc_scanstat', tr, profile)
    fs = load_module('patch_soc_fastscan', tr, profile)
    fn = load_module('patch_soc_fnnotify', tr, profile)
    pv = load_module('patch_version', tr, profile)
    if 'switch_decode' in profile:
        ms.hw_fn = lambda: switch_decoder(profile['switch_decode'], ms.GPIO_IN, ms.HW_FN)
    if 'fn_tables' in profile:
        ms.FN_TABLES = tuple(int(x, 16) for x in profile['fn_tables'])
    if tr.failed:
        print('\n'.join('UNMAPPED ' + f for f in tr.failed))
        raise SystemExit('some addresses could not be translated')

    steps = {}
    img = bd.apply(bytearray(stock)); steps['s1'] = bytes(img)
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
            ('emu_soc_scanstat', [paths['soc']]),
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
