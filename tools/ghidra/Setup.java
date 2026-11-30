// 导入后：补内存块（RAM、外设、ROM 占位），设置 Thumb，给已知入口建函数
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.*;
import ghidra.program.model.mem.*;
import ghidra.program.model.lang.*;
import java.math.BigInteger;

public class Setup extends GhidraScript {
    void block(String name, long start, long len, boolean vol) throws Exception {
        Memory m = currentProgram.getMemory();
        Address a = toAddr(start);
        if (m.getBlock(a) != null) return;
        MemoryBlock b = m.createUninitializedBlock(name, a, len, false);
        b.setRead(true); b.setWrite(true); b.setExecute(name.equals("ROM")); b.setVolatile(vol);
    }
    public void run() throws Exception {
        setAnalysisOption(currentProgram, "ARM Aggressive Instruction Finder", "true");
        block("ROM", 0x0, 0x10000, false);
        block("RAM", 0x20000, 0x10000, false);
        block("PERIPH", 0xF0000, 0x10000, true);
        Register tmode = currentProgram.getRegister("TMode");
        Address s = toAddr(0x1000200), e = toAddr(0x1000200 + currentProgram.getMemory().getBlock(toAddr(0x1000200)).getSize() - 1);
        currentProgram.getProgramContext().setValue(tmode, s, e, BigInteger.ONE);
        for (long ent : new long[]{0x1000400L, 0x1010400L, 0x1010200L, 0x1000200L}) {
            disassemble(toAddr(ent));
            createFunction(toAddr(ent), null);
        }
    }
}
