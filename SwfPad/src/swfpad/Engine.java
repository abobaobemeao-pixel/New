package swfpad;

import com.jpexs.decompiler.flash.SWF;
import com.jpexs.decompiler.flash.abc.ABC;
import com.jpexs.decompiler.flash.abc.ABCInputStream;
import com.jpexs.decompiler.flash.abc.ScriptPack;
import com.jpexs.decompiler.flash.abc.avm2.AVM2Code;
import com.jpexs.decompiler.flash.abc.avm2.CodeStats;
import com.jpexs.decompiler.flash.abc.avm2.instructions.AVM2Instruction;
import com.jpexs.decompiler.flash.abc.avm2.instructions.construction.NewFunctionIns;
import com.jpexs.decompiler.flash.abc.avm2.parser.AVM2ParseException;
import com.jpexs.decompiler.flash.abc.avm2.parser.pcode.ASM3Parser;
import com.jpexs.decompiler.flash.abc.avm2.parser.pcode.MissingSymbolHandler;
import com.jpexs.decompiler.flash.abc.avm2.parser.script.AbcIndexing;
import com.jpexs.decompiler.flash.abc.avm2.parser.script.ActionScript3Parser;
import com.jpexs.decompiler.flash.abc.types.ClassInfo;
import com.jpexs.decompiler.flash.abc.types.ConvertData;
import com.jpexs.decompiler.flash.abc.types.Float4;
import com.jpexs.decompiler.flash.abc.types.InstanceInfo;
import com.jpexs.decompiler.flash.abc.types.MethodBody;
import com.jpexs.decompiler.flash.abc.types.Multiname;
import com.jpexs.decompiler.flash.abc.types.traits.Trait;
import com.jpexs.decompiler.flash.abc.types.traits.TraitClass;
import com.jpexs.decompiler.flash.abc.types.traits.TraitFunction;
import com.jpexs.decompiler.flash.abc.types.traits.TraitMethodGetterSetter;
import com.jpexs.decompiler.flash.action.ActionList;
import com.jpexs.decompiler.flash.action.parser.ActionParseException;
import com.jpexs.decompiler.flash.action.parser.pcode.ASMParser;
import com.jpexs.decompiler.flash.action.parser.script.ActionScript2Parser;
import com.jpexs.decompiler.flash.configuration.Configuration;
import com.jpexs.decompiler.flash.configuration.CustomConfigurationKeys;
import com.jpexs.decompiler.flash.exporters.modes.ScriptExportMode;
import com.jpexs.decompiler.flash.helpers.CodeFormatting;
import com.jpexs.decompiler.flash.helpers.HighlightedText;
import com.jpexs.decompiler.flash.helpers.HighlightedTextWriter;
import com.jpexs.decompiler.flash.importers.As3ScriptReplaceException;
import com.jpexs.decompiler.flash.importers.As3ScriptReplaceExceptionItem;
import com.jpexs.decompiler.flash.importers.FFDecAs3ScriptReplacer;
import com.jpexs.decompiler.flash.tags.ABCContainerTag;
import com.jpexs.decompiler.flash.tags.DefineBinaryDataTag;
import com.jpexs.decompiler.flash.tags.Tag;
import com.jpexs.decompiler.flash.tags.base.ASMSource;
import com.jpexs.decompiler.graph.CompilationException;
import com.jpexs.helpers.MemoryInputStream;
import java.io.*;
import java.math.BigInteger;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.locks.ReentrantReadWriteLock;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.zip.GZIPInputStream;
import java.util.zip.GZIPOutputStream;

/** Everything that touches the SWF. All decompiling and compiling is done by FFDec's library. */
class Engine {

    static final int CACHE_FORMAT = 1;
    static final Pattern AIR_NAMES = Pattern.compile("flash\\.(filesystem|data|desktop|display\\.NativeWindow.*)");

    static class UserError extends Exception {
        UserError(String m) { super(m); }
    }

    static class Problem {
        final String message; final int line; final String severity;
        Problem(String message, long line, String severity) {
            this.message = plain(message); this.line = (int) Math.max(1, line); this.severity = severity;
        }
    }

    /** Turns the compiler's token names into the characters they stand for. */
    static String plain(String m) {
        if (m == null) {
            return "Unknown error";
        }
        String[] t = {"PARENT_OPEN", "(", "PARENT_CLOSE", ")", "CURLY_OPEN", "{", "CURLY_CLOSE", "}", "BRACKET_OPEN", "[",
            "BRACKET_CLOSE", "]", "SEMICOLON", ";", "COMMA", ",", "COLON", ":", "DOT", ".", "ASSIGN", "=", "EOF", "end of file",
            "IDENTIFIER", "a name", "STRING", "a string"};
        for (int i = 0; i < t.length; i += 2) {
            String c = t[i + 1];
            m = m.replaceAll("(?<![\\w'])" + t[i] + "(?![\\w'])", Matcher.quoteReplacement(c.length() < 3 ? "'" + c + "'" : c));
        }
        return m;
    }

    static class Unit {
        SWF swf; String label; boolean air;
        final Set<String> knownNames = new HashSet<>();
    }

    static class Script {
        String id, path; Unit unit; ScriptPack pack; ASMSource asm;
    }

    static class Method {
        int index; String name; boolean isStatic; int line; int anonymous;
    }

    static class Undo {
        String description; Set<String> changedBefore; Map<String, String> sourcesBefore;
        Tag tag; byte[] abcBytes; ASMSource asm; byte[] actionBytes; Unit unit;
    }

    final File file;
    final List<Unit> units = new ArrayList<>();
    final ReentrantReadWriteLock lock = new ReentrantReadWriteLock();
    volatile Map<String, Script> scripts = new LinkedHashMap<>();
    /** decompiled text of the current state, by script id */
    final Map<String, String> texts = new ConcurrentHashMap<>();
    /** what the user typed, kept so that comments and formatting survive reopening a tab */
    final Map<String, String> sources = new ConcurrentHashMap<>();
    final Set<String> changed = ConcurrentHashMap.newKeySet();
    final Deque<Undo> undo = new ArrayDeque<>();
    volatile int rev = 0;
    volatile int builtRev = 0;
    volatile boolean closed = false;
    final AtomicInteger indexed = new AtomicInteger();
    volatile boolean indexing = false;
    private String hash;

    Engine(File file) throws Exception {
        this.file = file;
        byte[] data = Files.readAllBytes(file.toPath());
        hash = new BigInteger(1, MessageDigest.getInstance("SHA-1").digest(data)).toString(16);
        SWF main;
        try {
            main = new SWF(new ByteArrayInputStream(data), file.getAbsolutePath(), file.getName(), true);
        } catch (Exception ex) {
            throw new UserError("Cannot read this SWF: " + msg(ex));
        }
        SWF.initPlayer();
        addUnit(main, "");
        for (Unit u : units) {
            u.swf.getAbcIndex(); // built once here, not by several threads at the same time
        }
        list();
        if (scripts.isEmpty()) {
            throw new UserError("No ActionScript found in this SWF.");
        }
    }

    private void addUnit(SWF swf, String label) {
        Unit u = new Unit();
        u.swf = swf;
        u.label = label;
        for (ABCContainerTag t : swf.getAbcList()) {
            ABC abc = t.getABC();
            for (int i = 1; i < abc.constants.getMultinameCount(); i++) {
                Multiname m = abc.constants.getMultiname(i);
                if (m != null && m.name_index > 0) {
                    u.knownNames.add(abc.constants.getString(m.name_index));
                }
            }
            for (int i = 1; i < abc.constants.getNamespaceCount(); i++) {
                int ni = abc.constants.getNamespace(i).name_index;
                String ns = ni > 0 ? abc.constants.getString(ni) : null;
                if (ns != null && AIR_NAMES.matcher(ns).matches()) {
                    u.air = true;
                }
            }
        }
        if (u.air) { // must be set before the class index is first used
            Configuration.getOrCreateSwfSpecificCustomConfiguration(swf.getShortPathTitle())
                    .setCustomData(CustomConfigurationKeys.KEY_LIBRARY, "" + SWF.LIBRARY_AIR);
        }
        units.add(u);
        for (Tag t : swf.getTags()) {
            if (t instanceof DefineBinaryDataTag && ((DefineBinaryDataTag) t).isSwfData()) {
                DefineBinaryDataTag bin = (DefineBinaryDataTag) t;
                try {
                    SWF inner = new SWF(new ByteArrayInputStream(bin.getDataBytes().getRangeData()), null,
                            "embedded " + bin.getCharacterId(), true);
                    bin.setInnerSwf(inner);
                    inner.binaryData = bin;
                    addUnit(inner, (label.isEmpty() ? "" : label + " > ") + "embedded " + bin.getCharacterId());
                } catch (Exception ex) {
                    System.err.println("Embedded SWF " + bin.getCharacterId() + " skipped: " + msg(ex));
                }
            }
        }
    }

    /** Rebuilds the id -> script table. Ids stay the same when code changes. */
    private void list() {
        Map<String, Script> map = new LinkedHashMap<>();
        for (int n = 0; n < units.size(); n++) {
            Unit u = units.get(n);
            for (ScriptPack p : u.swf.getAS3Packs()) {
                Script s = new Script();
                s.pack = p;
                s.path = p.getClassPath().toString();
                put(map, s, u, n);
            }
            if (!u.swf.isAS3()) {
                for (Map.Entry<String, ASMSource> e : u.swf.getASMs(true).entrySet()) {
                    Script s = new Script();
                    s.asm = e.getValue();
                    s.path = e.getKey().replace('\\', '/').replaceAll("^/+", "");
                    put(map, s, u, n);
                }
            }
        }
        scripts = map;
    }

    private static void put(Map<String, Script> map, Script s, Unit u, int n) {
        s.unit = u;
        String id = n + "|" + s.path;
        for (int i = 2; map.containsKey(id); i++) {
            id = n + "|" + s.path + "#" + i;
        }
        s.id = id;
        map.put(id, s);
    }

    Script get(String id) throws UserError {
        Script s = scripts.get(id);
        if (s == null) {
            throw new UserError("This script no longer exists: " + id);
        }
        return s;
    }

    boolean editable(Script s) {
        return s.pack == null || s.pack.isSimple;
    }

    // ---------------------------------------------------------------- reading

    String decompiled(String id) throws Exception {
        String t = texts.get(id);
        if (t != null) {
            return t;
        }
        lock.readLock().lock();
        try {
            Script s = get(id);
            // called directly instead of through SWF.getCached, whose bookkeeping is not safe for parallel use
            HighlightedTextWriter w = new HighlightedTextWriter(new CodeFormatting(), false);
            if (s.pack != null) {
                s.pack.toSource(s.unit.swf.getAbcIndex(), w, s.pack.abc.script_info.get(s.pack.scriptIndex).traits.traits,
                        new ConvertData(), ScriptExportMode.AS, false, false, false);
            } else {
                s.asm.getActionScriptSource(w, SWF.getCachedActionList(s.asm, new ArrayList<>()));
            }
            w.finishHilights();
            t = new HighlightedText(w).text.replace("\r\n", "\n");
            texts.put(id, t);
            return t;
        } finally {
            lock.readLock().unlock();
        }
    }

    String source(String id) throws Exception {
        String s = sources.get(id);
        return s != null ? s : decompiled(id);
    }

    List<Method> methods(String id) throws Exception {
        String text = source(id);
        lock.readLock().lock();
        try {
            Script s = get(id);
            List<Method> out = new ArrayList<>();
            if (s.asm != null) {
                Method m = new Method();
                m.index = -1;
                m.name = "whole script";
                m.line = 1;
                out.add(m);
                return out;
            }
            ABC abc = s.pack.abc;
            Set<Integer> seen = new HashSet<>();
            String[] lines = text.split("\n", -1);
            List<Trait> scriptTraits = abc.script_info.get(s.pack.scriptIndex).traits.traits;
            for (int ti : s.pack.traitIndices) {
                Trait t = scriptTraits.get(ti);
                if (t instanceof TraitClass) {
                    int ci = ((TraitClass) t).class_info;
                    InstanceInfo ii = abc.instance_info.get(ci);
                    ClassInfo cl = abc.class_info.get(ci);
                    String cn = name(t, abc);
                    add(out, seen, abc, ii.iinit_index, cn, "constructor " + cn, false, lines);
                    traits(out, seen, abc, ii.instance_traits.traits, false, lines);
                    traits(out, seen, abc, cl.static_traits.traits, true, lines);
                    add(out, seen, abc, cl.cinit_index, null, "static initializer", true, lines);
                } else {
                    traits(out, seen, abc, Collections.singletonList(t), true, lines);
                }
            }
            if (s.pack.isSimple) {
                add(out, seen, abc, abc.script_info.get(s.pack.scriptIndex).init_index, null, "script initializer", true, lines);
            }
            return out;
        } finally {
            lock.readLock().unlock();
        }
    }

    private static String name(Trait t, ABC abc) {
        return t.getName(abc).getName(new LinkedHashSet<>(), abc, abc.constants, null, true, false);
    }

    private void traits(List<Method> out, Set<Integer> seen, ABC abc, List<Trait> traits, boolean st, String[] lines) {
        for (Trait t : traits) {
            if (t instanceof TraitMethodGetterSetter) {
                String prefix = t.kindType == Trait.TRAIT_GETTER ? "get " : t.kindType == Trait.TRAIT_SETTER ? "set " : "";
                String n = prefix + name(t, abc);
                add(out, seen, abc, ((TraitMethodGetterSetter) t).method_info, n, n, st, lines);
            } else if (t instanceof TraitFunction) {
                String n = name(t, abc);
                add(out, seen, abc, ((TraitFunction) t).method_info, n, n, st, lines);
            }
        }
    }

    private void add(List<Method> out, Set<Integer> seen, ABC abc, int index, String fn, String label, boolean st, String[] lines) {
        MethodBody body = abc.findBody(index);
        if (body == null || !seen.add(index)) {
            return;
        }
        Method m = new Method();
        m.index = index;
        m.name = label;
        m.isStatic = st;
        if (fn != null) {
            Pattern p = Pattern.compile("\\bfunction\\s+" + Pattern.quote(fn).replace(" ", "\\E\\s+\\Q") + "\\s*\\(");
            for (int i = 0; i < lines.length; i++) {
                if (p.matcher(lines[i]).find() && (!st || lines[i].contains("static") || m.line == 0)) {
                    m.line = i + 1;
                    if (st == lines[i].contains("static")) {
                        break;
                    }
                }
            }
        }
        out.add(m);
        int n = 0;
        for (AVM2Instruction ins : body.getCode().code) {
            if (ins.definition instanceof NewFunctionIns && ins.operands[0] < abc.method_info.size()) {
                add(out, seen, abc, ins.operands[0], null, label + " > inner function " + (++n), st, lines);
                if (!out.isEmpty() && out.get(out.size() - 1).line == 0) {
                    out.get(out.size() - 1).line = m.line;
                }
            }
        }
    }

    String pcode(String id, int method) throws Exception {
        lock.readLock().lock();
        try {
            Script s = get(id);
            HighlightedTextWriter w = new HighlightedTextWriter(new CodeFormatting(), false);
            if (s.asm != null) {
                ActionList actions = SWF.getCachedActionList(s.asm, new ArrayList<>());
                s.asm.getASMSource(ScriptExportMode.PCODE, w, actions);
            } else {
                ABC abc = s.pack.abc;
                MethodBody body = abc.findBody(method);
                if (body == null) {
                    throw new UserError("This method has no code.");
                }
                body.getCode().toASMSource(abc, abc.constants, abc.method_info.get(method), body, ScriptExportMode.PCODE, w);
            }
            w.finishHilights();
            return new HighlightedText(w).text.replace("\r\n", "\n");
        } finally {
            lock.readLock().unlock();
        }
    }

    // ---------------------------------------------------------------- editing

    private Undo snapshot(Script s, String description) throws IOException {
        Undo u = new Undo();
        u.description = description;
        u.unit = s.unit;
        u.changedBefore = new HashSet<>(changed);
        u.sourcesBefore = new HashMap<>(sources);
        if (s.asm != null) {
            u.asm = s.asm;
            u.actionBytes = s.asm.getActionBytes().getRangeData();
        } else {
            snapshotAbc(u, s.pack.abc);
        }
        return u;
    }

    private static void snapshotAbc(Undo u, ABC abc) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        abc.saveToStream(b);
        u.tag = (Tag) abc.parentTag;
        u.abcBytes = b.toByteArray();
    }

    private void restore(Undo u) throws Exception {
        if (u.asm != null) {
            u.asm.setActionBytes(u.actionBytes);
            u.asm.setModified();
        } else {
            ABCContainerTag c = (ABCContainerTag) u.tag;
            AbcIndexing idx = u.unit.swf.getAbcIndex();
            idx.removeAbc(c.getABC());
            ABC abc = new ABC(new ABCInputStream(new MemoryInputStream(u.abcBytes)), u.unit.swf, c);
            c.setABC(abc);
            idx.addAbc(abc);
            idx.rebuildPkgToObjectsNameMap();
            u.tag.setModified(true);
        }
        refresh(u.unit);
    }

    private void refresh(Unit u) {
        u.swf.clearAllCache();
        list();
    }

    private void commit(Undo u, String id) {
        undo.push(u);
        long bytes = 0;
        for (Iterator<Undo> it = undo.iterator(); it.hasNext();) {
            Undo x = it.next();
            bytes += x.abcBytes != null ? x.abcBytes.length : x.actionBytes.length;
            if (bytes > 200_000_000L && x != u) {
                it.remove();
            }
        }
        changed.add(id);
        texts.remove(id);
        rev++;
    }

    /** Compiles ActionScript into the SWF in memory. On error nothing is changed. */
    List<Problem> compile(String id, String text) throws Exception {
        lock.writeLock().lock();
        try {
            Script s = get(id);
            if (!editable(s)) {
                throw new UserError("This script holds several public definitions, which FFDec cannot recompile. Edit its P-code instead.");
            }
            List<Problem> problems = new ArrayList<>();
            Undo u = snapshot(s, "ActionScript of " + s.path);
            try {
                if (s.asm != null) {
                    ActionScript2Parser par = new ActionScript2Parser(s.asm.getSwf(), s.asm);
                    s.asm.setActions(par.actionsFromString(text, s.asm.getSwf().getCharset()));
                    s.asm.setModified();
                } else {
                    SWF.uncache(s.pack);
                    s.pack.abc.replaceScriptPack(new FFDecAs3ScriptReplacer(s.unit.air), s.pack, text, new ArrayList<>());
                }
            } catch (As3ScriptReplaceException ex) {
                for (As3ScriptReplaceExceptionItem i : ex.getExceptionItems()) {
                    problems.add(new Problem(i.getMessage(), i.getLine(), "error"));
                }
            } catch (ActionParseException ex) {
                problems.add(new Problem(ex.text, ex.line, "error"));
            } catch (CompilationException ex) {
                problems.add(new Problem(ex.text, ex.line, "error"));
            } catch (Exception | StackOverflowError ex) {
                ex.printStackTrace();
                problems.add(new Problem("FFDec could not compile this: " + msg(ex), 1, "error"));
            }
            if (problems.isEmpty()) {
                refresh(s.unit);
                if (!scripts.containsKey(id)) {
                    problems.add(new Problem("The class or package name changed. Keep the name " + s.path
                            + ", or use New Class for a new one.", 1, "error"));
                }
            }
            if (!problems.isEmpty()) {
                restore(u);
                return problems;
            }
            commit(u, id);
            sources.put(id, text);
            return s.asm != null ? problems : unknownNames(id, text);
        } finally {
            lock.writeLock().unlock();
        }
    }

    /** FFDec accepts misspelled names. This reports names that neither the SWF nor the Flash API knows. */
    private List<Problem> unknownNames(String id, String text) throws Exception {
        Script s = get(id);
        ABC abc = s.pack.abc;
        AbcIndexing api = s.unit.air ? SWF.getAirGlobalAbcIndex() : SWF.getPlayerGlobalAbcIndex();
        Set<String> declared = new HashSet<>();
        for (Unit u : units) {
            for (ABCContainerTag t : u.swf.getAbcList()) {
                ABC a = t.getABC();
                a.script_info.forEach(x -> declare(declared, a, x.traits.traits));
                a.instance_info.forEach(x -> declare(declared, a, x.instance_traits.traits));
                a.class_info.forEach(x -> declare(declared, a, x.static_traits.traits));
            }
        }
        List<MethodBody> bodies = new ArrayList<>();
        for (Method m : methods(id)) {
            MethodBody b = abc.findBody(m.index);
            bodies.add(b);
            declare(declared, abc, b.traits.traits);
        }
        for (MethodBody b : bodies) { // names used as text, such as object keys
            for (AVM2Instruction ins : b.getCode().code) {
                for (int i = 0; i < ins.definition.operands.length; i++) {
                    if (ins.definition.operands[i] == AVM2Code.DAT_STRING_INDEX && ins.operands[i] > 0) {
                        declared.add(abc.constants.getString(ins.operands[i]));
                    }
                }
            }
        }
        Set<String> unknown = new LinkedHashSet<>();
        for (MethodBody b : bodies) {
            for (AVM2Instruction ins : b.getCode().code) {
                for (int i = 0; i < ins.definition.operands.length; i++) {
                    if (ins.definition.operands[i] == AVM2Code.DAT_MULTINAME_INDEX && ins.operands[i] > 0) {
                        Multiname m = abc.constants.getMultiname(ins.operands[i]);
                        String n = m != null && m.name_index > 0 ? abc.constants.getString(m.name_index) : null;
                        if (n != null && !n.isEmpty() && !n.equals("*") && !s.unit.knownNames.contains(n)
                                && !declared.contains(n) && !api.containsString(n)) {
                            unknown.add(n);
                        }
                    }
                }
            }
        }
        List<Problem> out = new ArrayList<>();
        for (String n : unknown) {
            Matcher m = Pattern.compile("(?<![\\w$])" + Pattern.quote(n) + "(?![\\w$])").matcher(text);
            int line = 1;
            if (m.find()) {
                for (int i = 0; i < m.start(); i++) {
                    if (text.charAt(i) == '\n') {
                        line++;
                    }
                }
            }
            out.add(new Problem("'" + n + "' is not declared anywhere in this SWF or the Flash API. Check the spelling.", line, "warning"));
        }
        return out;
    }

    private static void declare(Set<String> to, ABC abc, List<Trait> traits) {
        for (Trait t : traits) {
            Multiname m = abc.constants.getMultiname(t.name_index);
            if (m != null && m.name_index > 0) {
                to.add(abc.constants.getString(m.name_index));
            }
        }
    }

    /** Assembles P-code into the SWF in memory. On error nothing is changed. */
    List<Problem> assemble(String id, int method, String text, int expectedRev) throws Exception {
        lock.writeLock().lock();
        try {
            if (expectedRev != rev) {
                throw new UserError("The SWF changed since this P-code was loaded. Copy your edit, reopen the method and paste it.");
            }
            Script s = get(id);
            List<Problem> problems = new ArrayList<>();
            Undo u = snapshot(s, "P-code of " + s.path);
            MethodBody body = null;
            try {
                if (s.asm != null) {
                    s.asm.setActions(ASMParser.parse(0, true, text, s.asm.getSwf().version, false,
                            s.asm.getSwf().getCharset(), s.asm.getSwf().getSwfProfile()));
                    s.asm.setModified();
                } else {
                    ABC abc = s.pack.abc;
                    int bi = abc.findBodyIndex(method);
                    if (bi < 0) {
                        throw new UserError("This method has no code.");
                    }
                    body = abc.bodies.get(bi);
                    List<Trait> tr = abc.getMethodIndexing().findMethodTraits(s.pack, bi);
                    AVM2Code code = ASM3Parser.parse(abc, new StringReader(text), tr.size() == 1 ? tr.get(0) : null,
                            ADD_CONSTANTS, body, abc.method_info.get(method));
                    body.setCode(code);
                    abc.script_info.get(s.pack.scriptIndex).setModified(true);
                    u.tag.setModified(true);
                    s.unit.swf.getAbcIndex().refreshAbc(abc);
                }
            } catch (AVM2ParseException ex) {
                problems.add(new Problem(ex.text, ex.line, "error"));
            } catch (ActionParseException ex) {
                problems.add(new Problem(ex.text, ex.line, "error"));
            } catch (UserError ex) {
                throw ex;
            } catch (Exception | StackOverflowError ex) {
                ex.printStackTrace();
                problems.add(new Problem("FFDec could not assemble this: " + msg(ex), 1, "error"));
            }
            if (!problems.isEmpty()) {
                restore(u);
                return problems;
            }
            if (body != null) {
                problems.addAll(checkStack(s.pack.abc, body, text));
            }
            refresh(s.unit);
            commit(u, id);
            sources.remove(id);
            return problems;
        } finally {
            lock.writeLock().unlock();
        }
    }

    /** Catches the most common reasons for a VerifyError after hand-editing P-code. */
    private static List<Problem> checkStack(ABC abc, MethodBody body, String text) {
        List<Problem> out = new ArrayList<>();
        try {
            CodeStats st = body.getCode().getStats(abc, body, body.init_scope_depth, false);
            if (st == null) {
                out.add(new Problem("The stack depth is not the same on every path. Flash will probably reject this method (VerifyError).", 1, "warning"));
                return out;
            }
            limit(out, text, "maxstack", body.max_stack, st.maxstack);
            limit(out, text, "localcount", body.max_regs, st.maxlocal);
        } catch (Exception ex) {
            // the check is only a help, never a reason to refuse the edit
        }
        return out;
    }

    private static void limit(List<Problem> out, String text, String word, int declared, int needed) {
        if (needed > declared) {
            int line = 1;
            for (String l : text.split("\n", -1)) {
                if (l.trim().startsWith(word)) {
                    break;
                }
                line++;
            }
            out.add(new Problem(word + " is " + declared + " but the code needs " + needed
                    + ". Flash will reject this method (VerifyError).", line, "warning"));
        }
    }

    String addClass(String fullName) throws Exception {
        if (!fullName.matches("[A-Za-z_$][\\w$]*(\\.[A-Za-z_$][\\w$]*)*")) {
            throw new UserError("Not a valid class name: " + fullName);
        }
        lock.writeLock().lock();
        try {
            Unit u = units.get(0);
            List<ABCContainerTag> list = u.swf.getAbcList();
            if (list.isEmpty()) {
                throw new UserError("New classes need an ActionScript 3 SWF.");
            }
            String id = "0|" + fullName;
            if (scripts.containsKey(id)) {
                throw new UserError(fullName + " already exists.");
            }
            ABC abc = list.get(list.size() - 1).getABC();
            Script doc = scripts.get("0|" + u.swf.getDocumentClass());
            if (doc != null && doc.pack != null) {
                abc = doc.pack.abc;
            }
            Undo un = new Undo();
            un.unit = u;
            un.description = "new class " + fullName;
            un.changedBefore = new HashSet<>(changed);
            un.sourcesBefore = new HashMap<>(sources);
            snapshotAbc(un, abc);
            int dot = fullName.lastIndexOf('.');
            String src = "package " + (dot < 0 ? "" : fullName.substring(0, dot)) + "\n{\n   public class "
                    + fullName.substring(dot + 1) + "\n   {\n      \n      public function " + fullName.substring(dot + 1)
                    + "()\n      {\n         super();\n      }\n   }\n}\n";
            try {
                AbcIndexing idx = u.swf.getAbcIndex();
                idx.selectAbc(abc);
                new ActionScript3Parser(idx).addScript(src, fullName.replace('.', '/'), 0, 0, u.swf.getDocumentClass(), abc);
                un.tag.setModified(true);
                idx.refreshAbc(abc);
                refresh(u);
                if (!scripts.containsKey(id)) {
                    throw new UserError("FFDec did not add the class.");
                }
            } catch (Exception ex) {
                restore(un);
                throw ex;
            }
            commit(un, id);
            sources.put(id, src);
            return id;
        } finally {
            lock.writeLock().unlock();
        }
    }

    String undoLast() throws Exception {
        lock.writeLock().lock();
        try {
            Undo u = undo.poll();
            if (u == null) {
                throw new UserError("Nothing to undo.");
            }
            restore(u);
            Set<String> touched = new HashSet<>(changed);
            changed.clear();
            changed.addAll(u.changedBefore);
            sources.clear();
            sources.putAll(u.sourcesBefore);
            touched.forEach(texts::remove);
            rev++;
            return u.description;
        } finally {
            lock.writeLock().unlock();
        }
    }

    // ---------------------------------------------------------------- output

    File defaultOutput() {
        return new File(file.getParentFile(), file.getName().replaceAll("(?i)\\.swf$", "") + "_mod.swf");
    }

    /** Writes the SWF, reads it back to check it, and only then puts it in place. */
    void build(File out) throws Exception {
        if (out.getCanonicalFile().equals(file.getCanonicalFile())) {
            throw new UserError("Choose another name. The original SWF is never overwritten.");
        }
        lock.writeLock().lock();
        File tmp = null;
        try {
            tmp = File.createTempFile(".swfpad", ".tmp", out.getAbsoluteFile().getParentFile());
            SWF swf = units.get(0).swf;
            swf.saveNestedDefineBinaryData();
            try (OutputStream os = new BufferedOutputStream(new FileOutputStream(tmp))) {
                swf.saveTo(os);
            }
            int want = swf.isAS3() ? swf.getAS3Packs().size() : swf.getASMs(true).size();
            SWF check;
            try (InputStream is = new BufferedInputStream(new FileInputStream(tmp))) {
                check = new SWF(is, true);
            }
            int got = check.isAS3() ? check.getAS3Packs().size() : check.getASMs(true).size();
            if (want != got) {
                throw new UserError("The written SWF did not pass the check (" + got + " of " + want + " scripts). Nothing was saved.");
            }
            Files.move(tmp.toPath(), out.toPath(), StandardCopyOption.REPLACE_EXISTING);
            out.setReadable(true, false);
            builtRev = rev;
        } catch (IOException ex) {
            throw new UserError("Cannot write " + out + ": " + msg(ex));
        } finally {
            if (tmp != null) {
                tmp.delete();
            }
            lock.writeLock().unlock();
        }
    }

    // ---------------------------------------------------------------- search

    static class Hit {
        String id, path, text, methodName; int line, col, len, method; boolean pcode;
    }

    static class Search {
        final List<Hit> hits = Collections.synchronizedList(new ArrayList<>());
        final AtomicInteger done = new AtomicInteger();
        int total; volatile boolean cancelled, finished; long touched = System.currentTimeMillis();
    }

    static final int MAX_HITS = 3000;

    Search search(Pattern p, boolean pcode) {
        Search job = new Search();
        List<String> ids = new ArrayList<>(scripts.keySet());
        job.total = ids.size();
        AtomicInteger next = new AtomicInteger();
        int threads = Math.max(1, Runtime.getRuntime().availableProcessors() - 1);
        AtomicInteger running = new AtomicInteger(threads);
        for (int t = 0; t < threads; t++) {
            Thread th = new Thread(() -> {
                int i;
                while (!closed && !job.cancelled && job.hits.size() < MAX_HITS && (i = next.getAndIncrement()) < ids.size()) {
                    String id = ids.get(i);
                    try {
                        if (pcode) {
                            for (Method m : methods(id)) {
                                match(job, p, id, pcode(id, m.index), m);
                            }
                        } else {
                            match(job, p, id, source(id), null);
                        }
                    } catch (Exception | StackOverflowError ex) {
                        System.err.println("Search skipped " + id + ": " + msg(ex));
                    }
                    job.done.incrementAndGet();
                }
                if (running.decrementAndGet() == 0) {
                    job.finished = true;
                }
            }, "search");
            th.setDaemon(true);
            th.start();
        }
        return job;
    }

    private void match(Search job, Pattern p, String id, String text, Method m) {
        Script s = scripts.get(id);
        if (s == null) {
            return;
        }
        int line = 0;
        for (String l : text.split("\n", -1)) {
            line++;
            Matcher x = p.matcher(l);
            while (x.find() && x.end() > x.start()) {
                Hit h = new Hit();
                h.id = id;
                h.path = s.path;
                h.line = line;
                h.col = x.start() + 1;
                h.len = x.end() - x.start();
                int from = Math.max(0, x.start() - 60);
                h.text = l.substring(from, Math.min(l.length(), x.end() + 160));
                h.pcode = m != null;
                h.method = m == null ? -1 : m.index;
                h.methodName = m == null ? "" : m.name;
                job.hits.add(h);
                if (job.hits.size() >= MAX_HITS) {
                    return;
                }
            }
        }
    }

    /** Decompiles everything in the background, then keeps it on disk so the next start is instant. */
    void startIndexing(File cacheDir) {
        File cache = new File(cacheDir, hash + "-" + CACHE_FORMAT + ".gz");
        indexing = true;
        Thread t = new Thread(() -> {
            try {
                if (cache.isFile()) {
                    try (DataInputStream in = new DataInputStream(new BufferedInputStream(new GZIPInputStream(new FileInputStream(cache))))) {
                        int n = in.readInt();
                        for (int i = 0; i < n; i++) {
                            String id = in.readUTF();
                            byte[] b = new byte[in.readInt()];
                            in.readFully(b);
                            if (scripts.containsKey(id) && !changed.contains(id)) {
                                texts.putIfAbsent(id, new String(b, "UTF-8"));
                            }
                        }
                        cache.setLastModified(System.currentTimeMillis());
                    } catch (IOException ex) {
                        cache.delete();
                    }
                }
                List<String> ids = new ArrayList<>(scripts.keySet());
                boolean complete = true, fresh = !cache.isFile();
                for (String id : ids) {
                    if (closed) {
                        return;
                    }
                    try {
                        decompiled(id);
                    } catch (Exception | StackOverflowError ex) {
                        complete = false;
                        System.err.println("Index skipped " + id + ": " + msg(ex));
                    }
                    indexed.incrementAndGet();
                }
                if (fresh && complete && rev == 0) {
                    cacheDir.mkdirs();
                    File tmp = File.createTempFile("idx", ".tmp", cacheDir);
                    try (DataOutputStream out = new DataOutputStream(new BufferedOutputStream(new GZIPOutputStream(new FileOutputStream(tmp))))) {
                        out.writeInt(ids.size());
                        for (String id : ids) {
                            byte[] b = decompiled(id).getBytes("UTF-8");
                            out.writeUTF(id);
                            out.writeInt(b.length);
                            out.write(b);
                        }
                    }
                    if (rev == 0) {
                        Files.move(tmp.toPath(), cache.toPath(), StandardCopyOption.REPLACE_EXISTING);
                    }
                    tmp.delete();
                    File[] all = cacheDir.listFiles((d, n) -> n.endsWith(".gz"));
                    if (all != null && all.length > 10) {
                        Arrays.sort(all, Comparator.comparingLong(File::lastModified));
                        for (int i = 0; i < all.length - 10; i++) {
                            all[i].delete();
                        }
                    }
                }
            } catch (Exception ex) {
                System.err.println("Indexing stopped: " + msg(ex));
            } finally {
                indexing = false;
            }
        }, "index");
        t.setDaemon(true);
        t.setPriority(Thread.MIN_PRIORITY);
        t.start();
    }

    static String msg(Throwable t) {
        return t.getMessage() == null ? t.getClass().getSimpleName() : t.getMessage();
    }

    private static final MissingSymbolHandler ADD_CONSTANTS = new MissingSymbolHandler() {
        public boolean missingString(String v) { return true; }
        public boolean missingInt(long v) { return true; }
        public boolean missingUInt(long v) { return true; }
        public boolean missingDouble(double v) { return true; }
        public boolean missingDecimal(macromedia.asc.util.Decimal128 v) { return true; }
        public boolean missingFloat(float v) { return true; }
        public boolean missingFloat4(Float4 v) { return true; }
    };
}
