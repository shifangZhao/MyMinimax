package com.agent.my_agent_app

import android.content.Context
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * 内嵌 CPython 执行器（Chaquopy）。
 *
 * 两种用法：
 *  - run：一次性执行（等价 `python -c`），沙箱目录由 Dart 侧创建回收。
 *  - sessionStart/sessionExec：持久会话（等价电脑上开一个 Python 终端），
 *    变量、导入、cwd 在多次 exec 之间保留，支持多会话并行、后台长任务、增量日志。
 * 文件授权、路径映射、产物回收全部在 Dart 侧完成，这里不碰 SAF。
 */
class PythonRuntimeHandler(private val context: Context) {
    private data class PySession(
        val id: String,
        val name: String,
        val workdir: String,
        val logPath: String,
        val executor: java.util.concurrent.ExecutorService,
        @Volatile var state: String = "idle",   // idle / running / exited / cancelled
        @Volatile var exitCode: Int = 0,
        @Volatile var running: Boolean = false,
        val startedAt: Long = System.currentTimeMillis(),
    )

    private val sessions = ConcurrentHashMap<String, PySession>()
    private val oneShot = Executors.newFixedThreadPool(4) { r ->
        Thread(r, "python-one-shot").apply { isDaemon = true }
    }

    /**
     * Chaquopy 必须在拿到 Device 环境（AndroidPlatform）后才能启动解释器，
     * 否则会抛 "Cannot use GenericPlatform on Android"。
     * 这里做一次幂等启动，供 run / session / isAvailable 复用。
     */
    private fun python(): Python {
        if (!Python.isStarted()) {
            warmUp(context)
        }
        return Python.getInstance()
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "run" -> {
                val code = call.argument<String>("code") ?: ""
                val workdir = call.argument<String>("workdir") ?: ""
                val timeoutMs = (call.argument<Int>("timeoutMs") ?: 60000).toLong()
                if (code.isEmpty() || workdir.isEmpty()) {
                    result.error("bad_args", "code 和 workdir 不能为空", null)
                    return
                }
                oneShot.execute {
                    try {
                        val payload = python()
                            .getModule("runner")
                            .callAttr("run", code, workdir, timeoutMs / 1000.0)
                            .toString()
                        result.success(payload)
                    } catch (t: Throwable) {
                        result.error("python_error", t.message ?: t.toString(), null)
                    }
                }
            }
            "sessionStart" -> {
                val name = (call.argument<String>("name") ?: "python").trim().ifEmpty { "python" }
                val sid = UUID.randomUUID().toString().take(8)
                val dir = File(File(context.filesDir, "py_sessions"), sid)
                dir.mkdirs()
                val log = File(dir, "session.log")
                val s = PySession(
                    id = sid, name = name, workdir = dir.absolutePath,
                    logPath = log.absolutePath,
                    executor = Executors.newSingleThreadExecutor { r ->
                        Thread(r, "py-session-$sid").apply { isDaemon = true }
                    },
                )
                sessions[sid] = s
                try {
                    python().getModule("runner").callAttr("session_create", sid, s.workdir)
                } catch (t: Throwable) {
                    sessions.remove(sid)
                    result.error("session_error", t.message ?: t.toString(), null)
                    return
                }
                result.success(
                    JSONObject()
                        .put("session", sid)
                        .put("name", name)
                        .put("workdir", s.workdir)
                        .toString(),
                )
            }
            "sessionExec" -> {
                val sid = call.argument<String>("session") ?: ""
                val code = call.argument<String>("code") ?: ""
                val waitMs = (call.argument<Int>("waitMs") ?: 10000).toLong()
                val timeoutMs = (call.argument<Int>("timeoutMs") ?: 0).toLong()
                val s = sessions[sid]
                if (s == null) {
                    result.error("no_session", "会话不存在: $sid", null)
                    return
                }
                if (code.isBlank()) {
                    result.error("bad_args", "code 不能为空", null)
                    return
                }
                s.running = true
                s.state = "running"
                var payload: String? = null
                var error: Throwable? = null
                val done = CountDownLatch(1)
                s.executor.execute {
                    try {
                        val raw = python().getModule("runner").callAttr(
                            "session_exec", sid, code, s.logPath,
                            if (timeoutMs > 0) timeoutMs / 1000.0 else 0.0,
                        ).toString()
                        payload = raw
                        // 在这里就落状态，避免"命令跑完了但 state 还停在 running"
                        val o = JSONObject(raw)
                        s.exitCode = o.optInt("exitCode", 0)
                        s.state = when {
                            o.optBoolean("cancelled", false) -> "cancelled"
                            else -> "exited"
                        }
                    } catch (t: Throwable) {
                        error = t
                        s.state = "exited"
                    } finally {
                        s.running = false
                        done.countDown()
                    }
                }
                val finished = done.await(waitMs, TimeUnit.MILLISECONDS)
                if (error != null) {
                    s.state = "exited"
                    result.error("python_error", error!!.message ?: error.toString(), null)
                    return
                }
                if (!finished) {
                    // 命令仍在跑：立刻返回，让 Agent 用 python_status 拉增量输出
                    result.success(
                        JSONObject()
                            .put("session", sid)
                            .put("running", true)
                            .put("state", "running")
                            .toString(),
                    )
                    return
                }
                val obj = JSONObject(payload ?: "{}")
                s.exitCode = obj.optInt("exitCode", 0)
                s.state = when {
                    obj.optBoolean("cancelled", false) -> "cancelled"
                    obj.optBoolean("timedOut", false) -> "exited"
                    else -> "exited"
                }
                result.success(obj.toString())
            }
            "sessionStatus" -> {
                val sid = call.argument<String>("session") ?: ""
                val offset = call.argument<Int>("offset") ?: 0
                val waitMs = (call.argument<Int>("waitMs") ?: 0).toLong().coerceIn(0, 30000)
                val s = sessions[sid]
                if (s == null) {
                    result.error("no_session", "会话不存在: $sid", null)
                    return
                }
                // 文件读取与等待都放到后台线程，避免阻塞平台主线程
                Thread {
                        try {
                            if (waitMs > 0) {
                                val deadline = System.currentTimeMillis() + waitMs
                                while (s.running && System.currentTimeMillis() < deadline) {
                                    Thread.sleep(300)
                                }
                            }
                            val log = File(s.logPath)
                            var text = ""
                            if (log.exists()) {
                                val all = log.readText()
                                val capped = if (all.length > 200_000) all.takeLast(200_000) else all
                                val start = offset.coerceIn(0, capped.length)
                                text = capped.substring(start)
                            }
                            val nextOffset = offset + text.length
                            result.success(
                                JSONObject()
                                    .put("session", sid)
                                    .put("name", s.name)
                                    .put("state", if (s.running) "running" else s.state)
                                    .put("running", s.running)
                                    .put("exitCode", s.exitCode)
                                    .put("offset", nextOffset)
                                    .put("output", text)
                                    .put("startedAt", s.startedAt)
                                    .toString(),
                            )
                        } catch (t: Throwable) {
                            result.error("status_error", t.message ?: t.toString(), null)
                        }
                    }.start()
            }
            "sessionStop" -> {
                val sid = call.argument<String>("session") ?: ""
                val s = sessions[sid]
                if (s == null) {
                    result.error("no_session", "会话不存在: $sid", null)
                    return
                }
                try {
                    python().getModule("runner").callAttr("session_cancel", sid)
                } catch (_: Throwable) {
                }
                s.state = "cancelled"
                result.success(JSONObject().put("session", sid).put("state", "cancelling").toString())
            }
            "sessionList" -> {
                val arr = org.json.JSONArray()
                for (s in sessions.values) {
                    arr.put(
                        JSONObject()
                            .put("session", s.id)
                            .put("name", s.name)
                            .put("state", if (s.running) "running" else s.state)
                            .put("exitCode", s.exitCode)
                            .put("startedAt", s.startedAt),
                    )
                }
                result.success(JSONObject().put("sessions", arr).toString())
            }
            "sessionClose" -> {
                val sid = call.argument<String>("session") ?: ""
                val s = sessions.remove(sid)
                if (s != null) {
                    try {
                        python().getModule("runner").callAttr("session_close", sid)
                    } catch (_: Throwable) {
                    }
                    s.executor.shutdownNow()
                }
                result.success(JSONObject().put("ok", s != null).toString())
            }
            "isAvailable" -> {
                try {
                    val version = python().getModule("sys")
                        .get("version").toString()
                    result.success(version)
                } catch (t: Throwable) {
                    result.error("python_unavailable", t.message ?: t.toString(), null)
                }
            }
            else -> result.notImplemented()
        }
    }

    companion object {
        /** 进程内幂等启动一次 CPython，任何入口都可安全调用。 */
        fun warmUp(context: Context): String {
            if (!Python.isStarted()) {
                synchronized(PythonRuntimeHandler::class.java) {
                    if (!Python.isStarted()) {
                        Python.start(AndroidPlatform(context.applicationContext))
                    }
                }
            }
            return Python.getInstance().getModule("sys").get("version").toString()
        }
    }
}
