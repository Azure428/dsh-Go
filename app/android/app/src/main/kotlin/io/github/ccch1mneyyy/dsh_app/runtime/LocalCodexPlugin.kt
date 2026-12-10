// [custom:remote-agents]
// On-device Codex runtime manager running inside DSH-Go's bundled Ubuntu 24.04 ARM64 PRoot rootfs.
// Downloads official `@openai/codex-linux-arm64` static binary on demand (0 bytes APK bloat),
// supports ChatGPT OAuth device-code login and OpenAI/compatible API keys, and bridges
// `codex app-server` JSON-RPC frames directly over Flutter MethodChannel/EventChannel.

package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.system.Os
import android.system.OsConstants
import android.util.Base64
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedReader
import java.io.EOFException
import java.io.File
import java.io.FileOutputStream
import java.io.FilterInputStream
import java.io.InputStream
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.GZIPInputStream
import kotlin.concurrent.thread

class LocalCodexPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    companion object {
        private const val METHOD_CHANNEL = "io.github.ccch1mneyyy.dsh_app/local_codex"
        private const val EVENT_CHANNEL = "io.github.ccch1mneyyy.dsh_app/local_codex_events"
        private const val GUEST_BIN_DIR = "/root/.local/dsh-codex"
        private const val GUEST_BIN = "$GUEST_BIN_DIR/codex"
        private const val GUEST_WORKSPACE = "/root/workspace"
        private val NPM_REGISTRIES = listOf(
            "https://registry.npmmirror.com",
            "https://registry.npmjs.org",
        )
        private const val GITHUB_LATEST_RELEASE_URL = "https://api.github.com/repos/openai/codex/releases/latest"
        private val ANSI_REGEX = Regex("""\u001B\[[0-9;?]*[ -/]*[@-~]""")
        private val URL_REGEX = Regex("""https?://[^\s"'<>]+""")
        private val CODE_REGEX = Regex("""\b[A-Z0-9]{4,5}-[A-Z0-9]{4,5}\b""")
    }

    private lateinit var appContext: Context
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel

    private val main = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor { r -> Thread(r, "dsh-local-codex-io") }
    private val writeLock = Any()

    @Volatile private var eventSink: EventChannel.EventSink? = null
    @Volatile private var appServerProcess: Process? = null
    @Volatile private var appServerUsingTawc: Boolean = false
    @Volatile private var appServerWriter: OutputStreamWriter? = null
    @Volatile private var loginProcess: Process? = null
    @Volatile private var loginUsingTawc: Boolean = false
    @Volatile private var tawcFallback: Boolean = false
    @Volatile private var lastError: String? = null
    @Volatile private var deviceUrl: String? = null
    @Volatile private var deviceCode: String? = null
    private val installing = AtomicBoolean(false)
    private val loggingIn = AtomicBoolean(false)
    private val starting = AtomicBoolean(false)
    private val diagnosticLogs = ArrayDeque<String>()

    private fun logDiag(tag: String, msg: String) {
        val ts = java.text.SimpleDateFormat("HH:mm:ss", Locale.US).format(java.util.Date())
        synchronized(diagnosticLogs) {
            if (diagnosticLogs.size >= 60) diagnosticLogs.removeFirst()
            diagnosticLogs.addLast("[$ts] [$tag] $msg")
        }
    }

    private val rootfs: File get() = File(appContext.filesDir, "runtime/rootfs")
    private val hostBinDir: File get() = File(rootfs, "root/.local/dsh-codex")
    private val hostBin: File get() = File(hostBinDir, "codex")
    private val hostVersionFile: File get() = File(hostBinDir, "version.txt")
    private val hostEnvFile: File get() = File(hostBinDir, "env.json")
    private val hostCodexDir: File get() = File(rootfs, "root/.codex")
    private val hostAuthFile: File get() = File(hostCodexDir, "auth.json")
    private val hostConfigFile: File get() = File(hostCodexDir, "config.toml")
    private val hostWorkspaceDir: File get() = File(rootfs, "root/workspace")

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL).also { it.setMethodCallHandler(this) }
        events = EventChannel(binding.binaryMessenger, EVENT_CHANNEL).also { it.setStreamHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        stopAppServerInternal()
        cancelDeviceLoginInternal()
        ioExecutor.shutdownNow()
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
        eventSink = sink
        emitStatus()
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun emit(payload: Map<String, Any?>) {
        main.post {
            try {
                eventSink?.success(payload)
            } catch (_: Throwable) {
            }
        }
    }

    private fun buildStatusMap(): Map<String, Any?> {
        val rootReady = rootfs.isDirectory && File(rootfs, "usr/bin/env").exists()
        if (rootReady) {
            runCatching { hostWorkspaceDir.mkdirs() }
        }
        val binInstalled = rootReady && hostBin.isFile && hostBin.length() > 1024
        val version = if (hostVersionFile.isFile) runCatching { hostVersionFile.readText().trim() }.getOrNull() else null
        val savedEnv = readSavedEnv()
        val hasApiKey = !savedEnv["apiKey"].isNullOrBlank()
        val hasAuthJson = hostAuthFile.isFile && hostAuthFile.length() > 10
        val authMode = when {
            hasApiKey -> "apiKey"
            hasAuthJson -> "oauth"
            else -> "none"
        }
        return mapOf(
            "supported" to true,
            "rootfsInstalled" to rootReady,
            "installed" to binInstalled,
            "version" to version,
            "hasAuth" to (hasApiKey || hasAuthJson),
            "authMode" to authMode,
            "baseUrl" to savedEnv["baseUrl"],
            "running" to (appServerProcess?.isAlive == true),
            "executionMode" to (if (appServerProcess?.isAlive == true) (if (appServerUsingTawc) "tawcroot" else "proot") else null),
            "starting" to starting.get(),
            "installing" to installing.get(),
            "loggingIn" to loggingIn.get(),
            "deviceUrl" to deviceUrl,
            "deviceCode" to deviceCode,
            "defaultWorkspace" to GUEST_WORKSPACE,
            "lastError" to lastError,
        )
    }

    private fun emitStatus() {
        emit(mapOf("type" to "status", "status" to buildStatusMap()))
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(buildStatusMap())
            "install" -> handleInstall(result)
            "start" -> handleStart(result)
            "stop" -> {
                ioExecutor.execute {
                    stopAppServerInternal()
                    emitStatus()
                    main.post { result.success(buildStatusMap()) }
                }
            }
            "sendLine" -> {
                val line = call.argument<String>("line")
                if (line == null) {
                    result.error("INVALID_ARGS", "Missing line", null)
                    return
                }
                ioExecutor.execute {
                    try {
                        sendLineInternal(line)
                        main.post { result.success(true) }
                    } catch (e: Throwable) {
                        main.post { result.error("SEND_FAILED", e.message ?: e.toString(), null) }
                    }
                }
            }
            "configureApiKey" -> {
                val apiKey = call.argument<String>("apiKey")?.trim().orEmpty()
                val baseUrl = call.argument<String>("baseUrl")?.trim().orEmpty()
                if (apiKey.isEmpty()) {
                    result.error("INVALID_ARGS", "API Key 不能为空", null)
                    return
                }
                ioExecutor.execute {
                    try {
                        saveApiKeyInternal(apiKey, baseUrl)
                        stopAppServerInternal()
                        lastError = null
                        emitStatus()
                        main.post { result.success(buildStatusMap()) }
                    } catch (e: Throwable) {
                        main.post { result.error("AUTH_FAILED", e.message ?: e.toString(), null) }
                    }
                }
            }
            "startDeviceLogin" -> handleStartDeviceLogin(result)
            "cancelDeviceLogin" -> {
                cancelDeviceLoginInternal()
                emitStatus()
                result.success(buildStatusMap())
            }
            "logout" -> {
                ioExecutor.execute {
                    stopAppServerInternal()
                    cancelDeviceLoginInternal()
                    runCatching { hostAuthFile.delete() }
                    runCatching { hostEnvFile.delete() }
                    deviceUrl = null
                    deviceCode = null
                    lastError = null
                    emitStatus()
                    main.post { result.success(buildStatusMap()) }
                }
            }
            "getDiagnostics" -> {
                val lines = synchronized(diagnosticLogs) { diagnosticLogs.toList() }
                result.success(lines)
            }
            "fsList" -> {
                val path = call.argument<String>("path") ?: GUEST_WORKSPACE
                ioExecutor.execute {
                    try {
                        val res = fsListInternal(path)
                        main.post { result.success(res) }
                    } catch (e: Throwable) {
                        main.post { result.error("FS_ERROR", e.message ?: e.toString(), null) }
                    }
                }
            }
            "fsReadText" -> {
                val path = call.argument<String>("path") ?: ""
                val offset = call.argument<Int>("offset") ?: 0
                val limit = call.argument<Int>("limit") ?: 400
                ioExecutor.execute {
                    try {
                        val res = fsReadTextInternal(path, offset, limit)
                        main.post { result.success(res) }
                    } catch (e: Throwable) {
                        main.post { result.error("FS_ERROR", e.message ?: e.toString(), null) }
                    }
                }
            }
            "fsReadBytes" -> {
                val path = call.argument<String>("path") ?: ""
                val maxBytes = call.argument<Int>("maxBytes") ?: (6 * 1024 * 1024)
                ioExecutor.execute {
                    try {
                        val res = fsReadBytesInternal(path, maxBytes)
                        main.post { result.success(res) }
                    } catch (e: Throwable) {
                        main.post { result.error("FS_ERROR", e.message ?: e.toString(), null) }
                    }
                }
            }
            "fsWriteFile" -> {
                val cwd = call.argument<String>("cwd") ?: GUEST_WORKSPACE
                val name = call.argument<String>("name") ?: "upload.bin"
                val dataB64 = call.argument<String>("dataBase64") ?: ""
                ioExecutor.execute {
                    try {
                        val res = fsWriteFileInternal(cwd, name, dataB64)
                        main.post { result.success(res) }
                    } catch (e: Throwable) {
                        main.post { result.error("FS_ERROR", e.message ?: e.toString(), null) }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    // -------------------------------------------------------------------------
    // Container launch command builder (prefers zero-ptrace libtawcroot.so,
    // matching DSH-Go's default engine, with automatic fallback to libproot.so)
    // -------------------------------------------------------------------------

    private data class ContainerLaunch(
        val builder: ProcessBuilder,
        val usingTawc: Boolean,
    )

    private fun buildContainerProcess(
        guestCmd: List<String>,
        extraGuestEnv: Map<String, String> = emptyMap(),
        guestCwd: String = GUEST_WORKSPACE,
        allowTawc: Boolean = true,
    ): ContainerLaunch {
        require(rootfs.isDirectory && File(rootfs, "usr/bin/env").exists()) {
            "请先启动一次「本机 DSH 引擎」以完成内置 Ubuntu 运行时初始化"
        }
        runCatching { GuestSetup.writeResolvConf(appContext, rootfs) }
        val manifest = RuntimeManifest.load(appContext)
        val tmp = File(appContext.cacheDir, "proot-tmp").apply { mkdirs() }
        val vars = mapOf(
            "{NATIVE_LIB_DIR}" to appContext.applicationInfo.nativeLibraryDir,
            "{ROOTFS}" to rootfs.canonicalPath,
            "{TMP}" to tmp.absolutePath,
            "{FILES_DIR}" to appContext.filesDir.absolutePath,
            "{PORT}" to "0",
        )
        fun expand(s: String) = vars.entries.fold(s) { acc, (k, v) -> acc.replace(k, v) }

        val argv = ArrayList<String>()
        var foundEnv = false
        for (raw in manifest.launchArgv) {
            if (raw == "/usr/bin/env") {
                foundEnv = true
                break
            }
            if (raw.startsWith("--cwd=")) {
                // Keep `--cwd=/root` here so TawcrootLaunch.prepare matches the exact prefix;
                // PRoot fallback rewrites it to `guestCwd` below if tawcroot is not used.
                argv += "--cwd=/root"
            } else {
                argv += expand(raw)
            }
        }
        if (!foundEnv) {
            // Fallback explicit proot prefix matching runtime/lib/rtbuild.py
            argv.clear()
            argv += listOf(
                "${appContext.applicationInfo.nativeLibraryDir}/libproot.so",
                "--kill-on-exit", "--link2symlink", "--sysvipc", "-L", "-0",
                "--rootfs=${rootfs.canonicalPath}", "--cwd=/root",
                "-b", "/dev", "-b", "/dev/urandom:/dev/random",
                "-b", "/proc", "-b", "/sys", "-b", "/system", "-b", "/apex",
            )
        }

        val savedEnv = readSavedEnv()
        val guestEnv = LinkedHashMap<String, String>()
        guestEnv["HOME"] = "/root"
        guestEnv["USER"] = "root"
        guestEnv["CODEX_HOME"] = "/root/.codex"
        guestEnv["PATH"] = "$GUEST_BIN_DIR:/usr/local/bin:/usr/bin:/bin"
        guestEnv["TERM"] = "xterm-256color"
        guestEnv["LANG"] = "C.UTF-8"
        guestEnv["SSL_CERT_FILE"] = "/etc/ssl/certs/ca-certificates.crt"
        val apiKey = savedEnv["apiKey"]
        if (!apiKey.isNullOrBlank()) {
            guestEnv["OPENAI_API_KEY"] = apiKey
        }
        val baseUrl = savedEnv["baseUrl"]
        if (!baseUrl.isNullOrBlank()) {
            guestEnv["OPENAI_BASE_URL"] = baseUrl
        }
        guestEnv.putAll(extraGuestEnv)

        argv += "/usr/bin/env"
        argv += "-i"
        guestEnv.forEach { (k, v) -> argv += "$k=$v" }
        argv.addAll(guestCmd)

        val hostEnvMap = LinkedHashMap<String, String>()
        hostEnvMap["PATH"] = "/system/bin:/system/xbin"
        hostEnvMap["HOME"] = appContext.filesDir.absolutePath
        hostEnvMap["TMPDIR"] = tmp.absolutePath
        hostEnvMap["ANDROID_ROOT"] = System.getenv("ANDROID_ROOT") ?: "/system"
        hostEnvMap["ANDROID_DATA"] = System.getenv("ANDROID_DATA") ?: "/data"
        hostEnvMap["PROOT_TMP_DIR"] = tmp.absolutePath
        hostEnvMap["PROOT_LOADER"] = "${appContext.applicationInfo.nativeLibraryDir}/libproot-loader.so"
        hostEnvMap["PROOT_L2S_DIR"] = "${rootfs.canonicalPath}/root/.l2s"
        hostEnvMap["LD_LIBRARY_PATH"] = appContext.applicationInfo.nativeLibraryDir
        manifest.launchEnv.forEach { (k, v) -> hostEnvMap[k] = expand(v) }

        val canTryTawc = allowTawc &&
            !tawcFallback &&
            TawcrootLaunch.unavailable(appContext.applicationInfo.nativeLibraryDir, Build.VERSION.SDK_INT) == null &&
            DirectLaunch.compatibilityReason(rootfs) == null
        if (canTryTawc) {
            val tawcPlan = try {
                TawcrootLaunch.prepare(
                    rootfs.canonicalPath,
                    appContext.applicationInfo.nativeLibraryDir,
                    argv,
                    hostEnvMap,
                )
            } catch (e: TawcrootLaunch.Unsupported) {
                logDiag("launch", "tawcroot unsupported (${e.message}), using proot")
                null
            }
            if (tawcPlan != null) {
                try {
                    TawcrootLaunch.writeDevView(tawcPlan.devView)
                    val cwdDir = File(rootfs, guestCwd.removePrefix("/")).takeIf { it.isDirectory } ?: File(tawcPlan.cwd)
                    val pb = ProcessBuilder(tawcPlan.argv).directory(cwdDir)
                    val env = pb.environment()
                    env.clear()
                    env.putAll(tawcPlan.environment)
                    return ContainerLaunch(pb, usingTawc = true)
                } catch (e: Throwable) {
                    logDiag("launch", "tawcroot dev-view failed (${e.message}), using proot")
                }
            }
        }

        // PRoot fallback: apply requested guestCwd.
        for (i in argv.indices) {
            if (argv[i] == "/usr/bin/env") break
            if (argv[i].startsWith("--cwd=")) {
                argv[i] = "--cwd=$guestCwd"
                break
            }
        }
        val pb = ProcessBuilder(argv).directory(appContext.filesDir)
        val env = pb.environment()
        env.clear()
        env.putAll(hostEnvMap)
        return ContainerLaunch(pb, usingTawc = false)
    }

    private fun extractProcessPid(proc: Process): Int? {
        runCatching {
            val f = proc.javaClass.getDeclaredField("pid")
            f.isAccessible = true
            val v = f.getInt(proc)
            if (v > 0) return v
        }
        val match = Regex("""pid=(\d+)""").find(proc.toString())
        return match?.groupValues?.getOrNull(1)?.toIntOrNull()?.takeIf { it > 0 }
    }

    /**
     * Cleanly terminates either a tawcroot or PRoot child process.
     * Note: `libproot.so` ignores SIGTERM, so sending SIGQUIT first instructs PRoot
     * to kill every tracee instead of leaving orphaned `codex` processes behind.
     */
    private fun terminateProcessCleanly(proc: Process, usingTawc: Boolean) {
        if (!proc.isAlive) return
        if (usingTawc) {
            runCatching { proc.destroy() }
        } else {
            val pid = extractProcessPid(proc)
            if (pid != null) {
                runCatching { Os.kill(pid, OsConstants.SIGQUIT) }
            } else {
                runCatching { proc.destroy() }
            }
        }
        val deadline = System.nanoTime() + 500_000_000L
        while (proc.isAlive && System.nanoTime() < deadline) {
            runCatching { Thread.sleep(40) }
        }
        if (proc.isAlive) {
            runCatching { proc.destroyForcibly() }
        }
    }

    // -------------------------------------------------------------------------
    // On-demand download & install of official @openai/codex-linux-arm64
    // -------------------------------------------------------------------------

    private fun handleInstall(result: MethodChannel.Result) {
        if (!installing.compareAndSet(false, true)) {
            result.error("BUSY", "本机 Codex 正在安装中", null)
            return
        }
        lastError = null
        emitStatus()
        ioExecutor.execute {
            try {
                installCodexInternal()
                lastError = null
                installing.set(false)
                emitStatus()
                main.post { result.success(buildStatusMap()) }
            } catch (e: Throwable) {
                lastError = e.message ?: e.toString()
                installing.set(false)
                emitStatus()
                main.post { result.error("INSTALL_FAILED", lastError, null) }
            }
        }
    }

    private data class CodexDownloadCandidate(
        val sourceLabel: String,
        val version: String,
        val url: String,
    )

    private fun openFollowingRedirects(
        rawUrl: String,
        accept: String? = null,
        connectTimeoutMs: Int = 20000,
        readTimeoutMs: Int = 120000,
    ): HttpURLConnection {
        var current = URL(rawUrl)
        repeat(8) {
            val conn = (current.openConnection() as HttpURLConnection).apply {
                connectTimeout = connectTimeoutMs
                readTimeout = readTimeoutMs
                instanceFollowRedirects = false
                setRequestProperty("User-Agent", "dsh-go-local-codex/1.0")
                if (accept != null) setRequestProperty("Accept", accept)
            }
            val code = conn.responseCode
            if (code in listOf(301, 302, 303, 307, 308)) {
                val loc = conn.getHeaderField("Location")
                conn.disconnect()
                require(!loc.isNullOrBlank()) { "HTTP $code 缺少重定向地址" }
                current = URL(current, loc)
            } else {
                return conn
            }
        }
        throw RuntimeException("重定向次数过多: $rawUrl")
    }

    private fun fetchJson(url: String): JSONObject {
        val conn = openFollowingRedirects(url, accept = "application/json", connectTimeoutMs = 15000, readTimeoutMs = 20000)
        try {
            val code = conn.responseCode
            if (code !in 200..299) throw RuntimeException("HTTP $code from $url")
            val body = conn.inputStream.bufferedReader(StandardCharsets.UTF_8).use { it.readText() }
            return JSONObject(body)
        } finally {
            conn.disconnect()
        }
    }

    private fun resolveNpmCandidate(registry: String): CodexDownloadCandidate {
        val label = if (registry.contains("npmmirror")) "npmmirror 镜像" else "npmjs 官方"
        val latest = fetchJson("$registry/@openai/codex/latest")
        val baseVersion = latest.optString("version", "").trim()
        val optDeps = latest.optJSONObject("optionalDependencies")
        val armSpec = optDeps?.optString("@openai/codex-linux-arm64", "").orEmpty().trim()
        val armVersion = when {
            armSpec.contains("@openai/codex@") -> armSpec.substringAfter("@openai/codex@").trim()
            baseVersion.isNotEmpty() -> "$baseVersion-linux-arm64"
            else -> ""
        }
        require(armVersion.isNotEmpty()) { "未找到 linux-arm64 版本标记" }
        val armMeta = fetchJson("$registry/@openai/codex/$armVersion")
        val tarball = armMeta.optJSONObject("dist")?.optString("tarball", "").orEmpty().trim()
        require(tarball.isNotEmpty()) { "未返回 dist.tarball" }
        return CodexDownloadCandidate(
            sourceLabel = label,
            version = baseVersion.ifEmpty { armVersion },
            url = tarball,
        )
    }

    private fun resolveGithubCandidate(): CodexDownloadCandidate {
        val rel = fetchJson(GITHUB_LATEST_RELEASE_URL)
        val tag = rel.optString("tag_name", "latest").removePrefix("rust-v")
        val assets = rel.optJSONArray("assets")
        if (assets != null) {
            for (i in 0 until assets.length()) {
                val asset = assets.optJSONObject(i) ?: continue
                if (asset.optString("name") == "codex-aarch64-unknown-linux-musl.tar.gz") {
                    val url = asset.optString("browser_download_url", "").trim()
                    if (url.isNotEmpty()) {
                        return CodexDownloadCandidate("GitHub Releases", tag, url)
                    }
                }
            }
        }
        throw RuntimeException("Release 中未找到 codex-aarch64-unknown-linux-musl.tar.gz")
    }

    private class ProgressInputStream(
        input: InputStream,
        private val onBytes: (Long) -> Unit,
    ) : FilterInputStream(input) {
        private var total = 0L
        private var lastReportAt = 0L

        override fun read(): Int {
            val b = super.read()
            if (b >= 0) {
                total += 1
                maybeReport()
            }
            return b
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val n = super.read(b, off, len)
            if (n > 0) {
                total += n
                maybeReport()
            }
            return n
        }

        private fun maybeReport() {
            val now = System.currentTimeMillis()
            if (now - lastReportAt > 250) {
                lastReportAt = now
                onBytes(total)
            }
        }
    }

    private fun readFullyOrEof(input: InputStream, buf: ByteArray, len: Int): Boolean {
        var off = 0
        while (off < len) {
            val n = input.read(buf, off, len - off)
            if (n < 0) {
                if (off == 0) return false
                throw EOFException("压缩包流意外中断 ($off/$len)")
            }
            off += n
        }
        return true
    }

    private fun skipFully(input: InputStream, bytes: Long) {
        var rem = bytes
        val scratch = ByteArray(16 * 1024)
        while (rem > 0) {
            val toRead = minOf(rem, scratch.size.toLong()).toInt()
            val n = input.read(scratch, 0, toRead)
            if (n < 0) throw EOFException("跳过 tar 条目时流提前结束")
            rem -= n
        }
    }

    private fun parseTarSize(header: ByteArray): Long {
        val first = header[124].toInt() and 0xFF
        if ((first and 0x80) != 0) {
            // GNU base-256 big-endian binary size
            var v = 0L
            for (i in 125 until 136) {
                v = (v shl 8) or (header[i].toLong() and 0xFF)
            }
            return v
        }
        val raw = String(header, 124, 12, StandardCharsets.US_ASCII).trim { it <= ' ' || it == '\u0000' }
        return if (raw.isEmpty()) 0L else raw.toLong(8)
    }

    private fun parseTarCString(header: ByteArray, offset: Int, length: Int): String {
        var end = offset
        val limit = offset + length
        while (end < limit && header[end].toInt() != 0) end++
        return String(header, offset, end - offset, StandardCharsets.UTF_8)
    }

    private fun parsePaxPath(paxData: ByteArray): String? {
        val text = String(paxData, StandardCharsets.UTF_8)
        for (line in text.split('\n')) {
            val sp = line.indexOf(' ')
            if (sp <= 0) continue
            val kv = line.substring(sp + 1)
            if (kv.startsWith("path=")) return kv.removePrefix("path=")
        }
        return null
    }

    private fun isCodexBinaryEntry(entryPath: String, size: Long): Boolean {
        if (size < 1_000_000L) return false
        val norm = entryPath.trimStart('.', '/').replace('\\', '/')
        return norm == "codex" ||
            norm == "codex-aarch64-unknown-linux-musl" ||
            norm.endsWith("/bin/codex") ||
            norm.endsWith("/codex/codex") ||
            norm.endsWith("/codex-aarch64-unknown-linux-musl")
    }

    /**
     * Streams a `.tgz` / `.tar.gz` directly over HTTP, decompressing on the fly and extracting
     * ONLY the native ARM64 `codex` ELF binary (avoids writing ~150 MB tarball + ~410 MB full unpack).
     */
    private fun streamInstallFromTarGz(candidate: CodexDownloadCandidate) {
        val conn = openFollowingRedirects(candidate.url, connectTimeoutMs = 20000, readTimeoutMs = 120000)
        val partFile = File(hostBinDir, "codex.part")
        try {
            val code = conn.responseCode
            require(code in 200..299) { "下载失败 (HTTP $code)" }
            val totalBytes = conn.contentLengthLong
            val totalMbText = if (totalBytes > 0) String.format(Locale.US, "/%.0f MB", totalBytes / (1024.0 * 1024.0)) else ""
            emit(
                mapOf(
                    "type" to "installProgress",
                    "stage" to "download",
                    "progress" to 0.1,
                    "message" to "正在从 ${candidate.sourceLabel} 下载 Codex v${candidate.version}…",
                ),
            )

            val counting = ProgressInputStream(BufferedInputStream(conn.inputStream, 64 * 1024)) { readBytes ->
                val frac = if (totalBytes > 0) 0.1 + 0.78 * (readBytes.toDouble() / totalBytes.toDouble()) else 0.5
                val mb = String.format(Locale.US, "%.1f", readBytes / (1024.0 * 1024.0))
                emit(
                    mapOf(
                        "type" to "installProgress",
                        "stage" to "download",
                        "progress" to frac.coerceIn(0.1, 0.88),
                        "message" to "正在下载并解压 Codex v${candidate.version} ($mb$totalMbText)…",
                    ),
                )
            }

            var extracted = false
            GZIPInputStream(counting, 64 * 1024).use { tarIn ->
                val header = ByteArray(512)
                var pendingLongName: String? = null
                var pendingPaxPath: String? = null
                while (readFullyOrEof(tarIn, header, 512)) {
                    if (header.all { it.toInt() == 0 }) break
                    val size = parseTarSize(header)
                    val typeFlag = header[156].toInt().toChar()
                    val pad = ((512L - (size % 512L)) % 512L)

                    if (typeFlag == 'L') {
                        val nameBytes = ByteArray(size.toInt())
                        if (!readFullyOrEof(tarIn, nameBytes, nameBytes.size)) break
                        if (pad > 0) skipFully(tarIn, pad)
                        pendingLongName = String(nameBytes, StandardCharsets.UTF_8).trimEnd('\u0000')
                        continue
                    }
                    if (typeFlag == 'x') {
                        val paxBytes = ByteArray(size.toInt())
                        if (!readFullyOrEof(tarIn, paxBytes, paxBytes.size)) break
                        if (pad > 0) skipFully(tarIn, pad)
                        pendingPaxPath = parsePaxPath(paxBytes)
                        continue
                    }

                    val rawName = parseTarCString(header, 0, 100)
                    val prefix = parseTarCString(header, 345, 155)
                    val entryPath = pendingPaxPath
                        ?: pendingLongName
                        ?: if (prefix.isNotEmpty()) "$prefix/$rawName" else rawName
                    pendingLongName = null
                    pendingPaxPath = null

                    val isRegular = typeFlag == '0' || typeFlag == '\u0000'
                    if (isRegular && isCodexBinaryEntry(entryPath, size)) {
                        emit(
                            mapOf(
                                "type" to "installProgress",
                                "stage" to "extract",
                                "progress" to 0.88,
                                "message" to "正在写入本机 Codex 可执行文件…",
                            ),
                        )
                        partFile.delete()
                        val elfMagic = ByteArray(4)
                        var magicLen = 0
                        FileOutputStream(partFile).use { out ->
                            val buf = ByteArray(64 * 1024)
                            var remaining = size
                            while (remaining > 0) {
                                val toRead = minOf(remaining, buf.size.toLong()).toInt()
                                val n = tarIn.read(buf, 0, toRead)
                                if (n < 0) throw EOFException("写入 codex 二进制时流意外中断")
                                if (magicLen < 4) {
                                    val copy = minOf(4 - magicLen, n)
                                    System.arraycopy(buf, 0, elfMagic, magicLen, copy)
                                    magicLen += copy
                                }
                                out.write(buf, 0, n)
                                remaining -= n
                            }
                        }
                        require(
                            magicLen == 4 &&
                                elfMagic[0] == 0x7F.toByte() &&
                                elfMagic[1] == 'E'.code.toByte() &&
                                elfMagic[2] == 'L'.code.toByte() &&
                                elfMagic[3] == 'F'.code.toByte(),
                        ) {
                            "提取的 $entryPath 不是有效的 Linux ARM64 ELF 二进制"
                        }
                        hostBin.delete()
                        require(partFile.renameTo(hostBin)) { "无法写入 ${hostBin.absolutePath}" }
                        Os.chmod(hostBin.absolutePath, 493) // 0755
                        extracted = true
                        break
                    } else if (size > 0) {
                        skipFully(tarIn, size + pad)
                    }
                }
            }
            require(extracted && hostBin.isFile) { "压缩包内未找到 ARM64 codex 可执行文件" }
        } catch (e: Throwable) {
            runCatching { partFile.delete() }
            throw e
        } finally {
            conn.disconnect()
        }
    }

    private fun installCodexInternal() {
        require(rootfs.isDirectory && File(rootfs, "usr/bin/env").exists()) {
            "请先启动一次「本机 DSH 引擎」以初始化内置 Ubuntu 运行时"
        }
        hostBinDir.mkdirs()
        hostCodexDir.mkdirs()
        hostWorkspaceDir.mkdirs()

        emit(mapOf("type" to "installProgress", "stage" to "resolve", "progress" to 0.05, "message" to "正在查询最新 Codex ARM64 版本…"))

        // Resolve & download lazily tier-by-tier so npmmirror starts immediately without waiting on GitHub.
        val resolvers = listOf<Pair<String, () -> CodexDownloadCandidate>>(
            "npmmirror 镜像" to { resolveNpmCandidate(NPM_REGISTRIES[0]) },
            "npmjs 官方" to { resolveNpmCandidate(NPM_REGISTRIES[1]) },
            "GitHub Releases" to { resolveGithubCandidate() },
        )
        var chosen: CodexDownloadCandidate? = null
        val downloadErrors = ArrayList<String>()
        for ((tierLabel, resolveFn) in resolvers) {
            try {
                emit(mapOf("type" to "installProgress", "stage" to "resolve", "progress" to 0.07, "message" to "正在连接 $tierLabel…"))
                val candidate = resolveFn()
                streamInstallFromTarGz(candidate)
                chosen = candidate
                break
            } catch (e: Throwable) {
                downloadErrors += "$tierLabel: ${e.message ?: e.javaClass.simpleName}"
            }
        }
        require(chosen != null && hostBin.isFile) {
            "本机 Codex 下载安装失败（${downloadErrors.joinToString("；")}）"
        }

        emit(mapOf("type" to "installProgress", "stage" to "extract", "progress" to 0.94, "message" to "正在本机运行环境中校验 Codex…"))
        val proc = buildContainerProcess(listOf(GUEST_BIN, "--version"), guestCwd = "/root").builder.redirectErrorStream(true).start()
        val out = proc.inputStream.bufferedReader(StandardCharsets.UTF_8).use { it.readText() }
        val exitCode = proc.waitFor()
        require(exitCode == 0 && hostBin.isFile) {
            "本机 PRoot 校验失败 (code=$exitCode): ${out.takeLast(300)}"
        }

        val reportedVersion = out.lines().lastOrNull { it.trim().isNotEmpty() }?.trim() ?: chosen.version
        hostVersionFile.writeText(reportedVersion)
        ensureDefaultConfig(null)
        emit(mapOf("type" to "installProgress", "stage" to "done", "progress" to 1.0, "message" to "安装完成 ($reportedVersion)"))
    }

    private fun ensureDefaultConfig(customBaseUrl: String?, force: Boolean = false) {
        hostCodexDir.mkdirs()
        if (force || !hostConfigFile.exists() || !customBaseUrl.isNullOrBlank()) {
            val sb = StringBuilder()
            sb.appendLine("# Generated by DSH-Go Local Codex (PRoot-safe defaults)")
            sb.appendLine("approval_policy = \"on-request\"")
            sb.appendLine("sandbox_mode = \"danger-full-access\"")
            sb.appendLine("cli_auth_credentials_store = \"file\"")
            if (!customBaseUrl.isNullOrBlank()) {
                sb.appendLine("model_provider = \"custom\"")
                sb.appendLine("")
                sb.appendLine("[model_providers.custom]")
                sb.appendLine("name = \"Custom OpenAI\"")
                sb.appendLine("base_url = \"${customBaseUrl.replace("\"", "")}\"")
                sb.appendLine("env_key = \"OPENAI_API_KEY\"")
                sb.appendLine("wire_api = \"responses\"")
            }
            hostConfigFile.writeText(sb.toString())
        }
    }

    // -------------------------------------------------------------------------
    // Auth: API Key & ChatGPT Device-Code OAuth
    // -------------------------------------------------------------------------

    private fun readSavedEnv(): Map<String, String> {
        if (!hostEnvFile.isFile) return emptyMap()
        return try {
            val obj = JSONObject(hostEnvFile.readText())
            val out = HashMap<String, String>()
            val apiKey = obj.optString("apiKey", "")
            val baseUrl = obj.optString("baseUrl", "")
            if (apiKey.isNotEmpty()) out["apiKey"] = apiKey
            if (baseUrl.isNotEmpty()) out["baseUrl"] = baseUrl
            out
        } catch (_: Throwable) {
            emptyMap()
        }
    }

    private fun saveApiKeyInternal(apiKey: String, baseUrl: String) {
        hostBinDir.mkdirs()
        hostCodexDir.mkdirs()
        val envJson = JSONObject().apply {
            put("apiKey", apiKey)
            if (baseUrl.isNotEmpty()) put("baseUrl", baseUrl)
        }
        hostEnvFile.writeText(envJson.toString())
        val authJson = JSONObject().apply { put("OPENAI_API_KEY", apiKey) }
        hostAuthFile.writeText(authJson.toString())
        ensureDefaultConfig(baseUrl.ifEmpty { null }, force = true)
    }

    private fun handleStartDeviceLogin(result: MethodChannel.Result) {
        if (!hostBin.isFile) {
            result.error("NOT_INSTALLED", "请先安装本机 Codex", null)
            return
        }
        cancelDeviceLoginInternal()
        loggingIn.set(true)
        deviceUrl = null
        deviceCode = null
        lastError = null
        emitStatus()

        ioExecutor.execute {
            try {
                // Remove API key override when switching to ChatGPT OAuth login.
                runCatching { hostEnvFile.delete() }
                ensureDefaultConfig(null, force = true)
                val loginLaunch = buildContainerProcess(
                    listOf(GUEST_BIN, "login", "--device-auth"),
                    extraGuestEnv = mapOf("NO_COLOR" to "1", "CLICOLOR" to "0"),
                    guestCwd = "/root",
                )
                val proc = loginLaunch.builder.redirectErrorStream(true).start()
                loginProcess = proc
                loginUsingTawc = loginLaunch.usingTawc
                main.post { result.success(buildStatusMap()) }

                thread(name = "dsh-codex-login-pump", isDaemon = true) {
                    val buf = StringBuilder()
                    try {
                        BufferedReader(InputStreamReader(proc.inputStream, StandardCharsets.UTF_8)).use { reader ->
                            while (true) {
                                val rawLine = reader.readLine() ?: break
                                val line = ANSI_REGEX.replace(rawLine, "").trim()
                                buf.appendLine(line)
                                URL_REGEX.find(line)?.let { m ->
                                    if (m.value.contains("openai.com") || m.value.contains("chatgpt.com") || deviceUrl == null) {
                                        deviceUrl = m.value.trimEnd('.', ',', ')')
                                    }
                                }
                                CODE_REGEX.find(line)?.let { m ->
                                    deviceCode = m.value
                                }
                                emit(
                                    mapOf(
                                        "type" to "deviceLogin",
                                        "status" to "pending",
                                        "url" to deviceUrl,
                                        "code" to deviceCode,
                                        "line" to line,
                                    ),
                                )
                            }
                        }
                        val exitCode = proc.waitFor()
                        loggingIn.set(false)
                        if (loginProcess === proc) loginProcess = null
                        if (exitCode == 0) {
                            lastError = null
                            stopAppServerInternal()
                            // Start `codex app-server` immediately on the native side so the
                            // subsequent `emitStatus()` reports `hasAuth=true, running=true` atomically.
                            try {
                                startAppServerInternal()
                            } catch (e: Throwable) {
                                lastError = "登录成功，但启动本机 Codex 失败: ${e.message ?: e}"
                            }
                            emit(mapOf("type" to "deviceLogin", "status" to "success"))
                        } else {
                            val detail = buf.toString()
                                .lines()
                                .map { it.trim() }
                                .filter { it.isNotEmpty() && !it.startsWith("WARNING:") }
                                .takeLast(3)
                                .joinToString(" | ")
                            lastError = if (detail.isNotEmpty()) {
                                "设备码登录未完成 (code=$exitCode): $detail"
                            } else {
                                "设备码登录未完成 (code=$exitCode)"
                            }
                            emit(mapOf("type" to "deviceLogin", "status" to "failed", "error" to lastError, "output" to buf.toString().takeLast(500)))
                        }
                        emitStatus()
                    } catch (e: Throwable) {
                        loggingIn.set(false)
                        if (loginProcess === proc) loginProcess = null
                        lastError = e.message ?: e.toString()
                        emitStatus()
                    }
                }
            } catch (e: Throwable) {
                loggingIn.set(false)
                lastError = e.message ?: e.toString()
                emitStatus()
                main.post { result.error("LOGIN_FAILED", lastError, null) }
            }
        }
    }

    private fun cancelDeviceLoginInternal() {
        val p = loginProcess
        val wasTawc = loginUsingTawc
        loginProcess = null
        loginUsingTawc = false
        loggingIn.set(false)
        if (p != null) {
            terminateProcessCleanly(p, wasTawc)
        }
    }

    // -------------------------------------------------------------------------
    // Local `codex app-server` JSON-RPC lifecycle
    // -------------------------------------------------------------------------

    private fun handleStart(result: MethodChannel.Result) {
        if (appServerProcess?.isAlive == true) {
            result.success(buildStatusMap())
            return
        }
        starting.set(true)
        emitStatus()
        ioExecutor.execute {
            try {
                startAppServerInternal()
                lastError = null
                starting.set(false)
                emitStatus()
                main.post { result.success(buildStatusMap()) }
            } catch (e: Throwable) {
                lastError = e.message ?: e.toString()
                starting.set(false)
                logDiag("start", "failed: $lastError")
                emitStatus()
                main.post { result.error("START_FAILED", lastError, null) }
            }
        }
    }

    private fun startAppServerInternal() {
        if (appServerProcess?.isAlive == true) return
        require(hostBin.isFile) { "本机 Codex 尚未安装" }
        hostWorkspaceDir.mkdirs()
        ensureDefaultConfig(readSavedEnv()["baseUrl"])

        val launch = buildContainerProcess(
            listOf(GUEST_BIN, "app-server"),
            guestCwd = GUEST_WORKSPACE,
        )
        val modeLabel = if (launch.usingTawc) "tawcroot" else "proot"
        logDiag("app-server", "spawning codex app-server (mode=$modeLabel)")

        val startedAtMs = System.currentTimeMillis()
        val proc = launch.builder.start()
        appServerProcess = proc
        appServerUsingTawc = launch.usingTawc
        synchronized(writeLock) {
            appServerWriter = OutputStreamWriter(proc.outputStream, StandardCharsets.UTF_8)
        }

        thread(name = "dsh-codex-stdout", isDaemon = true) {
            try {
                BufferedReader(InputStreamReader(proc.inputStream, StandardCharsets.UTF_8)).use { reader ->
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isNotBlank()) {
                            emit(mapOf("type" to "frame", "line" to line))
                        }
                    }
                }
            } catch (_: Throwable) {
            }
        }

        val recentStderr = ArrayDeque<String>()
        thread(name = "dsh-codex-stderr", isDaemon = true) {
            try {
                BufferedReader(InputStreamReader(proc.errorStream, StandardCharsets.UTF_8)).use { reader ->
                    while (true) {
                        val rawLine = reader.readLine() ?: break
                        val line = ANSI_REGEX.replace(rawLine, "").trim()
                        if (line.isNotBlank()) {
                            logDiag("stderr", line)
                            synchronized(recentStderr) {
                                if (recentStderr.size >= 8) recentStderr.removeFirst()
                                recentStderr.addLast(line)
                            }
                            emit(mapOf("type" to "stderr", "line" to line))
                        }
                    }
                }
            } catch (_: Throwable) {
            }
        }

        thread(name = "dsh-codex-wait", isDaemon = true) {
            val code = try {
                proc.waitFor()
            } catch (_: InterruptedException) {
                -1
            }
            if (appServerProcess === proc) {
                appServerProcess = null
                appServerUsingTawc = false
                synchronized(writeLock) { appServerWriter = null }
                val uptimeMs = System.currentTimeMillis() - startedAtMs
                // If zero-ptrace tawcroot exits immediately on an unsupported kernel/device,
                // automatically fall back to PRoot once without disrupting the user.
                if (launch.usingTawc && code != 0 && uptimeMs < 4000L && !tawcFallback) {
                    tawcFallback = true
                    logDiag("fallback", "tawcroot exited in ${uptimeMs}ms (code=$code), retrying on proot")
                    ioExecutor.execute {
                        try {
                            startAppServerInternal()
                            emitStatus()
                        } catch (e: Throwable) {
                            lastError = e.message ?: e.toString()
                            emit(mapOf("type" to "exit", "code" to code, "error" to lastError))
                            emitStatus()
                        }
                    }
                    return@thread
                }
                val stderrSummary = synchronized(recentStderr) {
                    recentStderr.filter { !it.startsWith("WARNING:") }.takeLast(3).joinToString(" | ")
                }
                val exitErr = if (code != 0) {
                    if (stderrSummary.isNotEmpty()) "本机 Codex 进程异常退出 (code=$code): $stderrSummary"
                    else "本机 Codex 进程异常退出 (code=$code)"
                } else null
                if (exitErr != null) lastError = exitErr
                logDiag("exit", "mode=$modeLabel code=$code ${exitErr ?: "clean"}")
                emit(mapOf("type" to "exit", "code" to code, "error" to exitErr))
                emitStatus()
            }
        }
    }

    private fun stopAppServerInternal() {
        val p = appServerProcess
        val wasTawc = appServerUsingTawc
        appServerProcess = null
        appServerUsingTawc = false
        synchronized(writeLock) {
            runCatching { appServerWriter?.close() }
            appServerWriter = null
        }
        if (p != null) {
            terminateProcessCleanly(p, wasTawc)
        }
    }

    private fun sendLineInternal(line: String) {
        synchronized(writeLock) {
            val writer = appServerWriter ?: throw IllegalStateException("本机 Codex 尚未运行")
            writer.write(line)
            writer.write("\n")
            writer.flush()
        }
    }

    // -------------------------------------------------------------------------
    // Sandboxed guest filesystem helpers (strictly confined inside rootfs)
    // -------------------------------------------------------------------------

    private fun resolveGuestPath(guestPath: String): File {
        val rootCanonical = rootfs.canonicalFile
        val clean = guestPath.trim().ifEmpty { GUEST_WORKSPACE }
        val normalized = if (clean.startsWith("/")) clean else "$GUEST_WORKSPACE/$clean"
        val target = File(rootCanonical, normalized.removePrefix("/")).canonicalFile
        require(target.path == rootCanonical.path || target.path.startsWith(rootCanonical.path + File.separator)) {
            "路径超出本机运行时沙箱范围"
        }
        return target
    }

    private fun toGuestPath(file: File): String {
        val rootCanonical = rootfs.canonicalPath
        val rel = file.canonicalPath.removePrefix(rootCanonical).replace('\\', '/')
        return if (rel.startsWith("/")) rel else "/$rel"
    }

    private fun fsListInternal(guestPath: String): Map<String, Any?> {
        val dir = resolveGuestPath(guestPath)
        require(dir.isDirectory) { "目录不存在: $guestPath" }
        val entries = (dir.listFiles() ?: emptyArray())
            .filterNot { it.name.startsWith(".l2s") }
            .sortedWith(compareBy<File>({ !it.isDirectory }, { it.name.lowercase() }))
            .take(300)
            .map { f ->
                mapOf(
                    "name" to f.name,
                    "path" to toGuestPath(f),
                    "type" to if (f.isDirectory) "directory" else "file",
                    "size" to if (f.isFile) f.length() else 0L,
                )
            }
        return mapOf("path" to toGuestPath(dir), "entries" to entries, "truncated" to false)
    }

    private fun fsReadTextInternal(guestPath: String, offset: Int, limit: Int): Map<String, Any?> {
        val file = resolveGuestPath(guestPath)
        require(file.isFile) { "文件不存在: $guestPath" }
        val allLines = file.readLines(StandardCharsets.UTF_8)
        val start = offset.coerceIn(0, allLines.size)
        val end = (start + limit.coerceIn(1, 2000)).coerceAtMost(allLines.size)
        val slice = allLines.subList(start, end).joinToString("\n")
        return mapOf(
            "absolutePath" to toGuestPath(file),
            "text" to slice,
            "offset" to start,
            "lines" to (end - start),
            "eof" to (end >= allLines.size),
            "bytes" to file.length(),
        )
    }

    private fun fsReadBytesInternal(guestPath: String, maxBytes: Int): Map<String, Any?> {
        val file = resolveGuestPath(guestPath)
        require(file.isFile) { "文件不存在: $guestPath" }
        val bytes = file.readBytes()
        val limited = if (bytes.size > maxBytes) bytes.copyOf(maxBytes) else bytes
        return mapOf(
            "absolutePath" to toGuestPath(file),
            "data" to Base64.encodeToString(limited, Base64.NO_WRAP),
            "eof" to (bytes.size <= maxBytes),
            "bytes" to file.length(),
        )
    }

    private fun fsWriteFileInternal(cwd: String, name: String, dataBase64: String): Map<String, Any?> {
        val dir = resolveGuestPath(cwd)
        dir.mkdirs()
        val safeName = name.replace(Regex("""[/\\:*?"<>|]"""), "_").ifBlank { "upload.bin" }
        var target = File(dir, safeName)
        var counter = 1
        while (target.exists() && counter < 100) {
            val dot = safeName.lastIndexOf('.')
            target = if (dot > 0) {
                File(dir, "${safeName.substring(0, dot)}_$counter${safeName.substring(dot)}")
            } else {
                File(dir, "${safeName}_$counter")
            }
            counter++
        }
        val bytes = Base64.decode(dataBase64, Base64.DEFAULT)
        target.writeBytes(bytes)
        return mapOf(
            "path" to toGuestPath(target),
            "relativePath" to target.name,
            "bytes" to bytes.size,
        )
    }
}
