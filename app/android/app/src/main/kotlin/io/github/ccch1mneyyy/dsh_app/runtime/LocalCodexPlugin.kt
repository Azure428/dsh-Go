// [custom:remote-agents]
// On-device Codex runtime manager running inside DSH-Go's bundled Ubuntu 24.04 ARM64 PRoot rootfs.
// Downloads official `@openai/codex-linux-arm64` static binary on demand (0 bytes APK bloat),
// supports ChatGPT OAuth device-code login and OpenAI/compatible API keys, and bridges
// `codex app-server` JSON-RPC frames directly over Flutter MethodChannel/EventChannel.

package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedReader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.nio.charset.StandardCharsets
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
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
        private val NPM_METADATA_URLS = listOf(
            "https://registry.npmmirror.com/@openai/codex-linux-arm64/latest",
            "https://registry.npmjs.org/@openai/codex-linux-arm64/latest",
        )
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
    @Volatile private var appServerWriter: OutputStreamWriter? = null
    @Volatile private var loginProcess: Process? = null
    @Volatile private var lastError: String? = null
    @Volatile private var deviceUrl: String? = null
    @Volatile private var deviceCode: String? = null
    private val installing = AtomicBoolean(false)
    private val loggingIn = AtomicBoolean(false)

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
    // PRoot launch command builder (reuses DSH-Go's exact validated manifest)
    // -------------------------------------------------------------------------

    private fun buildProotProcess(
        guestCmd: List<String>,
        extraGuestEnv: Map<String, String> = emptyMap(),
        guestCwd: String = GUEST_WORKSPACE,
    ): ProcessBuilder {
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
                argv += "--cwd=$guestCwd"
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
                "--rootfs=${rootfs.canonicalPath}", "--cwd=$guestCwd",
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

        val pb = ProcessBuilder(argv).directory(appContext.filesDir)
        val hostEnv = pb.environment()
        hostEnv.clear()
        hostEnv["PATH"] = "/system/bin:/system/xbin"
        hostEnv["HOME"] = appContext.filesDir.absolutePath
        hostEnv["TMPDIR"] = tmp.absolutePath
        hostEnv["ANDROID_ROOT"] = System.getenv("ANDROID_ROOT") ?: "/system"
        hostEnv["ANDROID_DATA"] = System.getenv("ANDROID_DATA") ?: "/data"
        hostEnv["PROOT_TMP_DIR"] = tmp.absolutePath
        hostEnv["PROOT_LOADER"] = "${appContext.applicationInfo.nativeLibraryDir}/libproot-loader.so"
        hostEnv["PROOT_L2S_DIR"] = "${rootfs.canonicalPath}/root/.l2s"
        hostEnv["LD_LIBRARY_PATH"] = appContext.applicationInfo.nativeLibraryDir
        manifest.launchEnv.forEach { (k, v) -> hostEnv[k] = expand(v) }
        return pb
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

    private fun installCodexInternal() {
        require(rootfs.isDirectory && File(rootfs, "usr/bin/env").exists()) {
            "请先启动一次「本机 DSH 引擎」以初始化内置 Ubuntu 运行时"
        }
        hostBinDir.mkdirs()
        hostCodexDir.mkdirs()
        hostWorkspaceDir.mkdirs()

        emit(mapOf("type" to "installProgress", "stage" to "resolve", "progress" to 0.05, "message" to "正在查询最新 Codex ARM64 版本…"))

        var version = ""
        var tarballUrl = ""
        var lastMetaErr: Throwable? = null
        for (metaUrl in NPM_METADATA_URLS) {
            try {
                val conn = (URL(metaUrl).openConnection() as HttpURLConnection).apply {
                    connectTimeout = 15000
                    readTimeout = 20000
                    setRequestProperty("Accept", "application/json")
                }
                val code = conn.responseCode
                if (code !in 200..299) throw RuntimeException("HTTP $code from $metaUrl")
                val body = conn.inputStream.bufferedReader().use { it.readText() }
                val json = JSONObject(body)
                version = json.optString("version", "latest")
                tarballUrl = json.optJSONObject("dist")?.optString("tarball", "") ?: ""
                if (tarballUrl.isNotEmpty()) break
            } catch (e: Throwable) {
                lastMetaErr = e
            }
        }
        require(tarballUrl.isNotEmpty()) {
            "无法获取 @openai/codex-linux-arm64 下载地址: ${lastMetaErr?.message ?: "网络不可达"}"
        }

        val tgzFile = File(rootfs, "tmp/codex-linux-arm64.tgz")
        tgzFile.parentFile?.mkdirs()
        emit(mapOf("type" to "installProgress", "stage" to "download", "progress" to 0.1, "message" to "正在下载 Codex v$version…"))

        val dlConn = (URL(tarballUrl).openConnection() as HttpURLConnection).apply {
            connectTimeout = 20000
            readTimeout = 60000
            instanceFollowRedirects = true
        }
        val dlCode = dlConn.responseCode
        require(dlCode in 200..299) { "下载失败 (HTTP $dlCode)" }
        val totalBytes = dlConn.contentLengthLong
        var readBytes = 0L
        var lastReportAt = 0L
        BufferedInputStream(dlConn.inputStream).use { input ->
            FileOutputStream(tgzFile).use { output ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    output.write(buf, 0, n)
                    readBytes += n
                    val now = System.currentTimeMillis()
                    if (now - lastReportAt > 250) {
                        lastReportAt = now
                        val frac = if (totalBytes > 0) 0.1 + 0.7 * (readBytes.toDouble() / totalBytes.toDouble()) else 0.45
                        val mb = String.format("%.1f", readBytes / (1024.0 * 1024.0))
                        emit(mapOf("type" to "installProgress", "stage" to "download", "progress" to frac.coerceIn(0.1, 0.8), "message" to "正在下载 Codex v$version ($mb MB)…"))
                    }
                }
            }
        }

        emit(mapOf("type" to "installProgress", "stage" to "extract", "progress" to 0.85, "message" to "正在解压并部署到本机 Linux 运行时…"))
        val extractScript = """
            set -e
            rm -rf /tmp/codex-unpack
            mkdir -p /tmp/codex-unpack "$GUEST_BIN_DIR"
            tar -xzf /tmp/codex-linux-arm64.tgz -C /tmp/codex-unpack
            BIN=${'$'}(find /tmp/codex-unpack -type f -name codex | head -n 1)
            if [ -z "${'$'}BIN" ]; then echo "codex binary not found in package" >&2; exit 1; fi
            cp "${'$'}BIN" "$GUEST_BIN"
            chmod 0755 "$GUEST_BIN"
            rm -rf /tmp/codex-unpack /tmp/codex-linux-arm64.tgz
            "$GUEST_BIN" --version
        """.trimIndent()
        val proc = buildProotProcess(listOf("/bin/sh", "-c", extractScript), guestCwd = "/root").redirectErrorStream(true).start()
        val out = proc.inputStream.bufferedReader().use { it.readText() }
        val exitCode = proc.waitFor()
        require(exitCode == 0 && hostBin.isFile) {
            "解压/校验失败 (code=$exitCode): ${out.takeLast(300)}"
        }

        val reportedVersion = out.lines().lastOrNull { it.trim().isNotEmpty() }?.trim() ?: version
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
                val proc = buildProotProcess(
                    listOf(GUEST_BIN, "login", "--device-auth"),
                    guestCwd = "/root",
                ).redirectErrorStream(true).start()
                loginProcess = proc
                main.post { result.success(buildStatusMap()) }

                thread(name = "dsh-codex-login-pump", isDaemon = true) {
                    val buf = StringBuilder()
                    try {
                        BufferedReader(InputStreamReader(proc.inputStream, StandardCharsets.UTF_8)).use { reader ->
                            while (true) {
                                val line = reader.readLine() ?: break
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
                            emit(mapOf("type" to "deviceLogin", "status" to "success"))
                        } else {
                            lastError = "设备码登录未完成 (code=$exitCode)"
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
        loginProcess = null
        loggingIn.set(false)
        if (p != null) {
            runCatching { p.destroy() }
            runCatching { p.destroyForcibly() }
        }
    }

    // -------------------------------------------------------------------------
    // Local `codex app-server` JSON-RPC lifecycle
    // -------------------------------------------------------------------------

    private fun handleStart(result: MethodChannel.Result) {
        ioExecutor.execute {
            try {
                startAppServerInternal()
                lastError = null
                emitStatus()
                main.post { result.success(buildStatusMap()) }
            } catch (e: Throwable) {
                lastError = e.message ?: e.toString()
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

        val proc = buildProotProcess(
            listOf(GUEST_BIN, "app-server"),
            guestCwd = GUEST_WORKSPACE,
        ).start()
        appServerProcess = proc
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

        thread(name = "dsh-codex-stderr", isDaemon = true) {
            try {
                BufferedReader(InputStreamReader(proc.errorStream, StandardCharsets.UTF_8)).use { reader ->
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isNotBlank()) {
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
                synchronized(writeLock) { appServerWriter = null }
                emit(mapOf("type" to "exit", "code" to code))
                emitStatus()
            }
        }
    }

    private fun stopAppServerInternal() {
        val p = appServerProcess
        appServerProcess = null
        synchronized(writeLock) {
            runCatching { appServerWriter?.close() }
            appServerWriter = null
        }
        if (p != null) {
            runCatching { p.destroy() }
            runCatching { p.destroyForcibly() }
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
