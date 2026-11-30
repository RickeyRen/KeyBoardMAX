import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import java.nio.file.*;
public class AddFuncs extends GhidraScript {
    public void run() throws Exception {
        int made = 0;
        for (String l : Files.readAllLines(Paths.get(getScriptArgs()[0]))) {
            Address a = toAddr(Long.decode(l.trim()));
            if (getFunctionAt(a) != null) continue;
            if (getInstructionAt(a) == null) disassemble(a);
            if (getFunctionContaining(a) != null && !getFunctionContaining(a).getEntryPoint().equals(a)) {
                // 目标落在别的函数中间（比如尾部共享代码），也单独建
            }
            if (createFunction(a, null) != null) made++;
        }
        analyzeChanges(currentProgram);
        println("created " + made + " functions");
    }
}
