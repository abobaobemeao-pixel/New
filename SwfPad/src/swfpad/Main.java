package swfpad;

import com.eclipsesource.json.Json;
import com.eclipsesource.json.JsonArray;
import com.eclipsesource.json.JsonObject;
import com.eclipsesource.json.JsonValue;
import com.jpexs.decompiler.flash.abc.avm2.AVM2Code;
import com.jpexs.decompiler.flash.abc.avm2.instructions.InstructionDefinition;
import com.jpexs.decompiler.flash.configuration.AppDirectoryProvider;
import com.jpexs.decompiler.flash.configuration.Configuration;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.*;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.PosixFilePermissions;
import java.security.SecureRandom;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.regex.PatternSyntaxException;

/** Local web server behind the editor window. It only listens on this computer and needs a secret token. */
public class Main {

    static final String VERSION = "1.0";
    static final File HOME = new File(System.getProperty("user.home"));
    static final boolean MAC = System.getProperty("os.name").toLowerCase().contains("mac");
    static final File DATA = new File(HOME, MAC ? "Library/Application Support/SwfPad" : ".swfpad");
    static final File CACHE = MAC ? new File(HOME, "Library/Caches/SwfPad") : new File(DATA, "cache");
    static File appDir;
    static String token;
    static int port;
    static volatile Engine engine;
    static volatile File lastOutput;
    static final AtomicInteger windows = new AtomicInteger();
    static volatile long lastSeen = System.currentTimeMillis();
    static final Map<String, Engine.Search> searches = new ConcurrentHashMap<>();
    static final Runner runner = new Runner();
    static JsonObject settings = new JsonObject();

    public static void main(String[] args) throws Exception {
        boolean open = !Arrays.asList(args).contains("--no-window");
        appDir = new File(Main.class.getProtectionDomain().getCodeSource().getLocation().toURI()).getParentFile();
        DATA.mkdirs();
        File instance = new File(DATA, "instance.json");
        String running = open ? runningInstance(instance) : null;
        if (running != null) {
            openWindow(running);
            return;
        }
        loadSettings();
        separateFromFFDec();
        Configuration.playerLibLocation.set(new File(appDir, "flashlib/playerglobal32_0.swc").getAbsolutePath());
        Configuration.airLibLocation.set(new File(appDir, "flashlib/airglobal.swc").getAbsolutePath());

        byte[] rnd = new byte[24];
        new SecureRandom().nextBytes(rnd);
        token = Base64.getUrlEncoder().withoutPadding().encodeToString(rnd);
        HttpServer server = HttpServer.create(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0), 50);
        port = server.getAddress().getPort();
        server.setExecutor(Executors.newCachedThreadPool());
        server.createContext("/", Main::handle);
        server.start();
        Files.write(instance.toPath(), new JsonObject().add("port", port).add("token", token).toString().getBytes(StandardCharsets.UTF_8));
        restrict(instance.toPath());
        String url = "http://127.0.0.1:" + port + "/#" + token;
        System.out.println("SwfPad " + VERSION + " " + url);
        if (open) {
            openWindow(url);
        }
        while (true) { // quit some time after the last window closed, but keep unbuilt work alive
            Thread.sleep(3000);
            if (windows.get() > 0) {
                lastSeen = System.currentTimeMillis();
            }
            Engine e = engine;
            long limit = e != null && e.rev != e.builtRev ? 4 * 3600_000L : 90_000L;
            if (System.currentTimeMillis() - lastSeen > limit) {
                runner.stop();
                instance.delete();
                System.exit(0);
            }
        }
    }

    /**
     * The FFDec library reads the settings of an installed FFDec from the home folder. This gives it a folder
     * of its own, so those settings can neither stop SwfPad nor change its results. Must run before Configuration is used.
     */
    private static void separateFromFFDec() {
        File own = new File(DATA, "ffdec");
        own.mkdirs();
        System.setProperty("user.home", own.getPath());
        try {
            AppDirectoryProvider.getFFDecHome(); // remembers the folder from here on
        } finally {
            System.setProperty("user.home", HOME.getPath());
        }
    }

    private static void restrict(Path p) {
        try {
            Files.setPosixFilePermissions(p, PosixFilePermissions.fromString("rw-------"));
        } catch (Exception ex) {
            // not a POSIX file system
        }
    }

    private static String runningInstance(File f) {
        try {
            JsonObject o = Json.parse(new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8)).asObject();
            int p = o.getInt("port", 0);
            String t = o.getString("token", "");
            HttpURLConnection c = (HttpURLConnection) new URL("http://127.0.0.1:" + p + "/api/state").openConnection();
            c.setConnectTimeout(1000);
            c.setReadTimeout(2000);
            c.setRequestMethod("POST");
            c.setRequestProperty("X-Token", t);
            c.setDoOutput(true);
            c.getOutputStream().write("{}".getBytes(StandardCharsets.UTF_8));
            return c.getResponseCode() == 200 ? "http://127.0.0.1:" + p + "/#" + t : null;
        } catch (Exception ex) {
            return null;
        }
    }

    /** Uses a Chromium browser's app mode, which gives a plain window. Falls back to the default browser. */
    private static void openWindow(String url) throws IOException {
        if (MAC) {
            for (String app : new String[]{"Google Chrome", "Microsoft Edge", "Brave Browser", "Chromium", "Vivaldi"}) {
                if (new File("/Applications/" + app + ".app").exists() || new File(HOME, "Applications/" + app + ".app").exists()) {
                    new ProcessBuilder("open", "-na", app, "--args", "--app=" + url, "--window-size=1400,900").start();
                    return;
                }
            }
            new ProcessBuilder("open", url).start();
        } else {
            for (String app : new String[]{"google-chrome", "chromium", "microsoft-edge"}) {
                for (String dir : System.getenv("PATH").split(File.pathSeparator)) {
                    if (new File(dir, app).canExecute()) {
                        new ProcessBuilder(app, "--app=" + url).start();
                        return;
                    }
                }
            }
            new ProcessBuilder("xdg-open", url).start();
        }
    }

    // ---------------------------------------------------------------- http

    private static void handle(HttpExchange x) {
        try {
            String host = x.getRequestHeaders().getFirst("Host");
            if (!("127.0.0.1:" + port).equals(host)) { // stops other web sites from reaching this server
                send(x, 403, "text/plain", "Forbidden".getBytes());
                return;
            }
            String path = x.getRequestURI().getPath();
            if (!path.startsWith("/api/")) {
                file(x, path);
                return;
            }
            String t = x.getRequestHeaders().getFirst("X-Token");
            if (!token.equals(t) || !"POST".equals(x.getRequestMethod())) {
                send(x, 403, "text/plain", "Forbidden".getBytes());
                return;
            }
            if (path.equals("/api/alive")) {
                alive(x);
                return;
            }
            JsonObject out;
            try {
                if (path.equals("/api/upload")) {
                    out = upload(x);
                } else {
                    String body = new String(readAll(x.getRequestBody()), StandardCharsets.UTF_8);
                    out = api(path.substring(5), body.isEmpty() ? new JsonObject() : Json.parse(body).asObject());
                }
            } catch (Engine.UserError ex) {
                out = new JsonObject().add("error", ex.getMessage());
            } catch (OutOfMemoryError ex) {
                out = new JsonObject().add("error", "Out of memory. Close other apps, then build and restart SwfPad.");
            } catch (Throwable ex) {
                ex.printStackTrace();
                out = new JsonObject().add("error", "Unexpected problem: " + Engine.msg(ex));
            }
            send(x, 200, "application/json", out.toString().getBytes(StandardCharsets.UTF_8));
        } catch (IOException ex) {
            // the window went away
        } finally {
            x.close();
        }
    }

    private static void alive(HttpExchange x) throws IOException {
        windows.incrementAndGet();
        try {
            x.sendResponseHeaders(200, 0);
            OutputStream os = x.getResponseBody();
            while (true) {
                os.write('.');
                os.flush();
                Thread.sleep(3000);
            }
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
        } finally {
            windows.decrementAndGet();
            lastSeen = System.currentTimeMillis();
        }
    }

    private static void send(HttpExchange x, int code, String type, byte[] data) throws IOException {
        x.getResponseHeaders().set("Content-Type", type + (type.startsWith("text") || type.endsWith("json") ? "; charset=utf-8" : ""));
        x.getResponseHeaders().set("X-Content-Type-Options", "nosniff");
        x.getResponseHeaders().set("Content-Security-Policy",
                "default-src 'self'; script-src 'self' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; worker-src 'self' blob:; img-src 'self' data:; font-src 'self' data:; frame-ancestors 'none'");
        x.sendResponseHeaders(code, data.length == 0 ? -1 : data.length);
        x.getResponseBody().write(data);
    }

    private static void file(HttpExchange x, String path) throws IOException {
        File root = new File(appDir, "web").getCanonicalFile();
        File f = new File(root, path.equals("/") ? "index.html" : path).getCanonicalFile();
        if (!f.getPath().startsWith(root.getPath() + File.separator) || !f.isFile()) {
            send(x, 404, "text/plain", "Not found".getBytes());
            return;
        }
        String n = f.getName();
        String type = n.endsWith(".html") ? "text/html" : n.endsWith(".js") ? "text/javascript" : n.endsWith(".css") ? "text/css"
                : n.endsWith(".ttf") ? "font/ttf" : n.endsWith(".svg") ? "image/svg+xml" : n.endsWith(".png") ? "image/png" : "application/octet-stream";
        send(x, 200, type, Files.readAllBytes(f.toPath()));
    }

    private static byte[] readAll(InputStream in) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        byte[] buf = new byte[65536];
        int n;
        while ((n = in.read(buf)) > 0) {
            b.write(buf, 0, n);
        }
        return b.toByteArray();
    }

    // ---------------------------------------------------------------- api

    private static Engine eng() throws Engine.UserError {
        Engine e = engine;
        if (e == null) {
            throw new Engine.UserError("Open a SWF first.");
        }
        return e;
    }

    private static JsonObject api(String cmd, JsonObject in) throws Exception {
        String id = in.getString("id", "");
        switch (cmd) {
            case "state":
                return state();
            case "ls":
                return ls(in.getString("path", ""));
            case "open":
                return open(new File(in.getString("path", "")));
            case "tree":
                return tree();
            case "source":
                return new JsonObject().add("text", eng().source(id)).add("editable", eng().editable(eng().get(id)))
                        .add("rev", eng().rev).add("methods", methods(id));
            case "decompiled":
                return new JsonObject().add("text", eng().decompiled(id));
            case "pcode":
                return new JsonObject().add("rev", eng().rev).add("text", eng().pcode(id, in.getInt("method", -1)));
            case "compile":
                return result(eng().compile(id, in.getString("text", "")), id);
            case "assemble":
                return result(eng().assemble(id, in.getInt("method", -1), in.getString("text", ""), in.getInt("rev", -1)), id);
            case "addClass": { // the change first, then the state that includes it
                String added = eng().addClass(in.getString("name", "").trim());
                return state().add("id", added);
            }
            case "undo": {
                String undone = eng().undoLast();
                return state().add("undone", undone);
            }
            case "build":
                return build(in.getString("path", ""));
            case "search":
                return search(in);
            case "hits":
                return hits(in);
            case "run":
                return run();
            case "output":
                return runner.read(in.getInt("from", 0));
            case "stop":
                runner.stop();
                return new JsonObject();
            case "reveal":
                if (MAC && lastOutput != null) {
                    new ProcessBuilder("open", "-R", lastOutput.getPath()).start();
                }
                return new JsonObject();
            case "opcodes":
                return opcodes();
            default:
                throw new Engine.UserError("Unknown request " + cmd);
        }
    }

    private static JsonArray strings(Collection<String> c) {
        JsonArray a = new JsonArray();
        c.forEach(a::add);
        return a;
    }

    static JsonObject state() {
        JsonObject o = new JsonObject().add("version", VERSION).add("recent", recent()).add("home", HOME.getPath()).add("mac", MAC);
        Engine e = engine;
        if (e != null) {
            boolean air = false;
            for (Engine.Unit u : e.units) {
                air |= u.air;
            }
            o.add("file", e.file.getPath()).add("name", e.file.getName()).add("count", e.scripts.size())
                    .add("changed", strings(e.changed)).add("rev", e.rev).add("unbuilt", e.rev != e.builtRev)
                    .add("undo", e.undo.isEmpty() ? "" : e.undo.peek().description).add("air", air)
                    .add("as3", e.units.get(0).swf.isAS3())
                    .add("output", (lastOutput != null ? lastOutput : e.defaultOutput()).getPath())
                    .add("indexing", e.indexing).add("indexed", e.indexed.get());
        }
        return o;
    }

    private static JsonArray recent() {
        JsonArray a = new JsonArray();
        for (JsonValue v : settings.get("recent") == null ? new JsonArray() : settings.get("recent").asArray()) {
            if (new File(v.asString()).isFile()) {
                a.add(v.asString());
            }
        }
        return a;
    }

    private static JsonObject ls(String p) throws Engine.UserError {
        File dir = p.isEmpty() ? HOME : new File(p);
        if (dir.isFile()) {
            dir = dir.getParentFile();
        }
        File[] list = dir.listFiles();
        if (list == null) {
            throw new Engine.UserError("Cannot read this folder: " + dir + (MAC ? "\nmacOS may be blocking it: System Settings > Privacy & Security > Files and Folders." : ""));
        }
        Arrays.sort(list, (a, b) -> a.isDirectory() != b.isDirectory() ? (a.isDirectory() ? -1 : 1) : a.getName().compareToIgnoreCase(b.getName()));
        JsonArray items = new JsonArray();
        for (File f : list) {
            boolean d = f.isDirectory();
            if (!f.getName().startsWith(".") && (d || f.getName().toLowerCase().endsWith(".swf"))) {
                items.add(new JsonObject().add("name", f.getName()).add("path", f.getPath()).add("dir", d).add("size", d ? 0 : f.length()));
            }
        }
        return new JsonObject().add("path", dir.getPath()).add("parent", dir.getParent() == null ? "" : dir.getParent()).add("items", items);
    }

    private static synchronized JsonObject open(File f) throws Exception {
        if (!f.isFile()) {
            throw new Engine.UserError("File not found: " + f);
        }
        Engine e = new Engine(f.getAbsoluteFile());
        Engine old = engine;
        if (old != null) {
            old.closed = true;
        }
        searches.clear();
        runner.stop();
        lastOutput = null;
        engine = e;
        e.startIndexing(CACHE);
        JsonArray r = new JsonArray().add(f.getAbsolutePath());
        for (JsonValue v : recent()) {
            if (!v.asString().equals(f.getAbsolutePath()) && r.size() < 10) {
                r.add(v);
            }
        }
        settings.set("recent", r);
        saveSettings();
        return state();
    }

    /** A file dropped on the window has no path, so a copy goes to ~/SwfPad. */
    private static JsonObject upload(HttpExchange x) throws Exception {
        String name = java.net.URLDecoder.decode(String.valueOf(x.getRequestHeaders().getFirst("X-Name")), "UTF-8");
        name = new File(name.replace('\\', '/')).getName();
        if (!name.toLowerCase().endsWith(".swf") || name.startsWith(".")) {
            throw new Engine.UserError("Drop a .swf file.");
        }
        byte[] data = readAll(x.getRequestBody());
        File dir = new File(HOME, "SwfPad");
        dir.mkdirs();
        File f = new File(dir, name);
        for (int i = 2; f.exists() && !Arrays.equals(Files.readAllBytes(f.toPath()), data); i++) {
            f = new File(dir, name.replaceAll("(?i)\\.swf$", "") + " " + i + ".swf");
        }
        Files.write(f.toPath(), data);
        return open(f);
    }

    private static JsonObject tree() throws Exception {
        Engine e = eng();
        JsonArray a = new JsonArray();
        for (Engine.Script s : e.scripts.values()) {
            a.add(new JsonArray().add(s.id).add(s.path).add(e.units.indexOf(s.unit)).add(s.pack != null));
        }
        JsonArray u = new JsonArray();
        e.units.forEach(x -> u.add(x.label));
        return new JsonObject().add("scripts", a).add("units", u);
    }

    private static JsonArray methods(String id) throws Exception {
        JsonArray a = new JsonArray();
        for (Engine.Method m : eng().methods(id)) {
            a.add(new JsonObject().add("index", m.index).add("name", m.name).add("line", m.line).add("static", m.isStatic));
        }
        return a;
    }

    private static JsonObject result(List<Engine.Problem> problems, String id) throws Exception {
        JsonArray a = new JsonArray();
        boolean ok = true;
        for (Engine.Problem p : problems) {
            ok &= !p.severity.equals("error");
            a.add(new JsonObject().add("message", p.message).add("line", p.line).add("severity", p.severity));
        }
        JsonObject o = new JsonObject().add("ok", ok).add("problems", a).add("state", state());
        if (ok) {
            o.add("text", eng().source(id)).add("methods", methods(id)).add("rev", eng().rev);
        }
        return o;
    }

    private static JsonObject build(String path) throws Exception {
        Engine e = eng();
        File out = path.isEmpty() ? (lastOutput != null ? lastOutput : e.defaultOutput()) : new File(path);
        if (!out.isAbsolute()) {
            out = new File(e.file.getParentFile(), path);
        }
        if (!out.getName().toLowerCase().endsWith(".swf")) {
            out = new File(out.getPath() + ".swf");
        }
        long t = System.currentTimeMillis();
        e.build(out);
        lastOutput = out;
        return state().add("size", out.length()).add("ms", System.currentTimeMillis() - t);
    }

    private static JsonObject search(JsonObject in) throws Exception {
        for (Engine.Search s : searches.values()) {
            s.cancelled = true;
        }
        searches.clear();
        String q = in.getString("q", "");
        if (q.isEmpty()) {
            return new JsonObject();
        }
        Pattern p;
        try {
            String re = in.getBoolean("regex", false) ? q : Pattern.quote(q);
            if (in.getBoolean("word", false)) {
                re = "(?<![\\w$])(?:" + re + ")(?![\\w$])";
            }
            p = Pattern.compile(re, in.getBoolean("matchCase", false) ? 0 : Pattern.CASE_INSENSITIVE | Pattern.UNICODE_CASE);
        } catch (PatternSyntaxException ex) {
            throw new Engine.UserError("Not a valid regular expression: " + ex.getDescription());
        }
        String job = UUID.randomUUID().toString();
        searches.put(job, eng().search(p, in.getBoolean("pcode", false)));
        return new JsonObject().add("job", job);
    }

    private static JsonObject hits(JsonObject in) {
        Engine.Search s = searches.get(in.getString("job", ""));
        if (s == null) {
            return new JsonObject().add("gone", true);
        }
        boolean fin = s.finished; // read before the hits, so none are missed
        int from = in.getInt("from", 0);
        JsonArray a = new JsonArray();
        synchronized (s.hits) {
            for (int i = from; i < s.hits.size(); i++) {
                Engine.Hit h = s.hits.get(i);
                a.add(new JsonObject().add("id", h.id).add("path", h.path).add("line", h.line).add("col", h.col).add("len", h.len)
                        .add("text", h.text).add("pcode", h.pcode).add("method", h.method).add("methodName", h.methodName));
            }
        }
        return new JsonObject().add("hits", a).add("done", s.done.get()).add("total", s.total).add("finished", fin)
                .add("capped", s.hits.size() >= Engine.MAX_HITS);
    }

    private static JsonObject opcodes() {
        JsonArray a = new JsonArray();
        Set<String> seen = new TreeSet<>();
        for (InstructionDefinition d : AVM2Code.instructionSet) {
            if (d != null && d.instructionName != null) {
                seen.add(d.instructionName);
            }
        }
        seen.forEach(a::add);
        return new JsonObject().add("opcodes", a);
    }

    // ---------------------------------------------------------------- run

    static File findAdl() {
        List<File> sdks = new ArrayList<>();
        String env = System.getenv("AIR_SDK");
        if (env != null) {
            sdks.add(new File(env));
        }
        String set = settings.getString("airSdk", "");
        if (!set.isEmpty()) {
            sdks.add(new File(set));
        }
        for (String d : new String[]{"sdks/air", "sdks", "Library/AIRSDK"}) {
            File[] l = new File(HOME, d).listFiles((x, n) -> n.toLowerCase().contains("air"));
            if (l != null) {
                Arrays.sort(l, Comparator.reverseOrder());
                sdks.addAll(Arrays.asList(l));
            }
        }
        for (File s : sdks) {
            File adl = new File(s, "bin/adl");
            if (adl.isFile()) {
                return adl;
            }
        }
        return null;
    }

    private static JsonObject run() throws Exception {
        Engine e = eng();
        if (lastOutput == null || e.rev != e.builtRev) {
            build("");
        }
        File adl = findAdl();
        if (adl == null) {
            throw new Engine.UserError("AIR SDK not found. Install it with the AIR SDK Manager in ~/sdks/air, or start SwfPad with AIR_SDK set.");
        }
        File dir = lastOutput.getParentFile();
        String xml = null;
        for (String p : new String[]{"META-INF/AIR/application.xml", "application.xml"}) {
            File f = new File(e.file.getParentFile(), p);
            if (f.isFile()) {
                xml = new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8);
                xml = xml.replaceFirst("(?s)<content>.*?</content>", Matcher.quoteReplacement("<content>" + esc(lastOutput.getName()) + "</content>"));
                break;
            }
        }
        if (xml == null) {
            com.jpexs.decompiler.flash.types.RECT r = e.units.get(0).swf.displayRect;
            xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<application xmlns=\"http://ns.adobe.com/air/application/51.0\">\n"
                    + "  <id>local.swfpad.preview</id>\n  <filename>SwfPadPreview</filename>\n  <versionNumber>1.0.0</versionNumber>\n"
                    + "  <initialWindow>\n    <content>" + esc(lastOutput.getName()) + "</content>\n    <visible>true</visible>\n"
                    + "    <width>" + Math.max(200, r.getWidth() / 20) + "</width>\n    <height>" + Math.max(200, r.getHeight() / 20 + 28)
                    + "</height>\n  </initialWindow>\n</application>\n";
        }
        File desc = new File(DATA, "preview-app.xml");
        Files.write(desc.toPath(), xml.getBytes(StandardCharsets.UTF_8));
        runner.start(Arrays.asList(adl.getPath(), desc.getPath(), dir.getPath()), dir);
        return state();
    }

    private static String esc(String s) {
        return s.replace("&", "&amp;").replace("<", "&lt;");
    }

    static class Runner {
        private Process process;
        private final List<String> lines = new ArrayList<>();
        private boolean running;

        synchronized void start(List<String> cmd, File dir) throws Engine.UserError {
            stop();
            lines.clear();
            lines.add("> " + String.join(" ", cmd));
            try {
                process = new ProcessBuilder(cmd).directory(dir).redirectErrorStream(true).start();
            } catch (IOException ex) {
                throw new Engine.UserError("Could not start the player: " + Engine.msg(ex));
            }
            running = true;
            Process p = process;
            Thread t = new Thread(() -> {
                try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
                    String l;
                    while ((l = r.readLine()) != null) {
                        add(p, l);
                    }
                    int code = p.waitFor();
                    add(p, "> player closed" + (code == 0 ? "" : " (exit code " + code + ")"));
                } catch (Exception ex) {
                    add(p, "> player stopped");
                }
                synchronized (this) {
                    if (process == p) {
                        running = false;
                    }
                }
            }, "player");
            t.setDaemon(true);
            t.start();
        }

        private synchronized void add(Process p, String l) {
            if (process == p && lines.size() < 20000) {
                lines.add(l);
            }
        }

        synchronized void stop() {
            if (process != null && process.isAlive()) {
                process.destroy();
            }
        }

        synchronized JsonObject read(int from) {
            return new JsonObject().add("lines", strings(from < lines.size() ? new ArrayList<>(lines.subList(Math.max(0, from), lines.size())) : new ArrayList<>()))
                    .add("next", lines.size()).add("running", running);
        }
    }

    // ---------------------------------------------------------------- settings

    private static void loadSettings() {
        try {
            settings = Json.parse(new String(Files.readAllBytes(new File(DATA, "settings.json").toPath()), StandardCharsets.UTF_8)).asObject();
        } catch (Exception ex) {
            settings = new JsonObject();
        }
    }

    private static void saveSettings() {
        try {
            Files.write(new File(DATA, "settings.json").toPath(), settings.toString().getBytes(StandardCharsets.UTF_8));
        } catch (IOException ex) {
            System.err.println("Settings not saved: " + Engine.msg(ex));
        }
    }
}
