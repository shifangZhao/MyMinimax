"""PocketAgent 内嵌 Python 执行器。

由 Kotlin 侧通过 Chaquopy 调用：runner.run(code, workdir, timeout_s) -> JSON 字符串。
职责很窄：换工作目录、抓 stdout/stderr、超时中断、异常转文本。
不做任何文件授权判断 —— 沙箱目录由 Dart 侧创建和回收。
"""

import contextlib
import io
import json
import os
import sys
import threading
import traceback
import _thread


def _interrupt_main():
    _thread.interrupt_main()


# 单次执行回传给 Kotlin/Dart 的输出上限。超过就截断并留下明确标记，
# 避免一次 print 循环把 MethodChannel 和日志文件撑爆。
_MAX_OUTPUT_BYTES = 200 * 1024


def _truncate_output(text, keep="head"):
    """按 UTF-8 字节截断输出；keep=tail 时保留末尾（traceback 更有用）。"""
    raw = text.encode("utf-8", "replace")
    if len(raw) <= _MAX_OUTPUT_BYTES:
        return text
    note = "\n...[输出已截断：仅保留%s 200KB，原 %d 字节]\n" % (
        "前" if keep == "head" else "后",
        len(raw),
    )
    kept = raw[:_MAX_OUTPUT_BYTES] if keep == "head" else raw[-_MAX_OUTPUT_BYTES:]
    body = kept.decode("utf-8", "replace")
    return (body + note) if keep == "head" else (note + body)


# ── 持久会话（像电脑上开一个 Python 终端）──────────────────────────────
# sid -> {"globals": dict, "workdir": str, "cancelled": bool}
_sessions = {}
_sessions_lock = threading.Lock()

# 并发会话必须按线程分流 stdout/stderr：contextlib.redirect_stdout 是进程级的，
# 两个会话同时跑会把输出写到同一个缓冲区。
_stdout_local = threading.local()
_stderr_local = threading.local()
_orig_stdout = sys.stdout
_orig_stderr = sys.stderr


class _StreamRouter(io.TextIOBase):
    def __init__(self, local, fallback):
        self._local = local
        self._fallback = fallback

    def write(self, s):
        sink = getattr(self._local, "sink", None)
        if sink is None:
            return self._fallback.write(s)
        return sink.write(s)

    def flush(self):
        sink = getattr(self._local, "sink", None)
        if sink is not None:
            sink.flush()
        else:
            try:
                self._fallback.flush()
            except Exception:
                pass

    def isatty(self):
        return False


sys.stdout = _StreamRouter(_stdout_local, _orig_stdout)
sys.stderr = _StreamRouter(_stderr_local, _orig_stderr)


class _Tee(io.TextIOBase):
    """同时写内存 buffer 和日志文件，保证长任务运行中也能被 status 读到。"""

    def __init__(self, buf, log_path):
        self._buf = buf
        self._file = open(log_path, "a", encoding="utf-8", errors="replace")

    def write(self, s):
        self._buf.write(s)
        try:
            self._file.write(s)
            self._file.flush()
        except Exception:
            pass
        return len(s)

    def flush(self):
        try:
            self._file.flush()
        except Exception:
            pass

    def close(self):
        try:
            self._file.close()
        except Exception:
            pass

    def isatty(self):
        return False


def session_create(sid, workdir):
    os.makedirs(workdir, exist_ok=True)
    with _sessions_lock:
        _sessions[sid] = {
            "globals": {"__name__": "__main__"},
            "workdir": workdir,
            "cancelled": False,
        }
    return json.dumps({"ok": True, "session": sid, "workdir": workdir})


def session_cancel(sid):
    with _sessions_lock:
        s = _sessions.get(sid)
        if s is not None:
            s["cancelled"] = True
    return json.dumps({"ok": s is not None})


def session_close(sid):
    with _sessions_lock:
        _sessions.pop(sid, None)
    return json.dumps({"ok": True})


def session_exec(sid, code, log_path, timeout_s=0.0, command_id=0):
    """在会话里执行一段代码：变量、导入、cwd 全部延续。

    每段代码等同于在同一个 REPL 里敲一次；输出同时写入 log_path，供增量拉取。
    """
    result = {"stdout": "", "stderr": "", "exitCode": 0,
              "timedOut": False, "cancelled": False, "commandId": command_id}
    out = io.StringIO()
    err = io.StringIO()

    with _sessions_lock:
        s = _sessions.get(sid)
    if s is None:
        result["exitCode"] = 1
        result["stderr"] = "会话不存在: %s" % sid
        return json.dumps(result, ensure_ascii=False)

    g = s["globals"]
    workdir = s["workdir"]
    s["cancelled"] = False
    os.makedirs(workdir, exist_ok=True)
    old_cwd = os.getcwd()
    added_path = False
    timer = None
    deadline = None
    if timeout_s and timeout_s > 0:
        import time as _time
        deadline = _time.monotonic() + timeout_s

    def _tracer(frame, event, arg):
        if s.get("cancelled"):
            raise KeyboardInterrupt("__pocket_cancel__")
        if deadline is not None:
            import time as _time
            if _time.monotonic() > deadline:
                raise KeyboardInterrupt("__pocket_timeout__")
        return _tracer

    try:
        os.chdir(workdir)
        if workdir not in sys.path:
            sys.path.insert(0, workdir)
            added_path = True

        if deadline is not None:
            import time as _time
            timer = threading.Timer(max(0.0, deadline - _time.monotonic()), _interrupt_main)
            timer.daemon = True
            timer.start()

        g["__file__"] = os.path.join(workdir, "main.py")
        stdout = _Tee(out, log_path)
        stderr = _Tee(err, log_path)
        try:
            # 按线程分流，不用进程级的 redirect_stdout
            _stdout_local.sink = stdout
            _stderr_local.sink = stderr
            old_trace = sys.gettrace()
            sys.settrace(_tracer)
            try:
                exec(compile(code, g["__file__"], "exec"), g)
            finally:
                sys.settrace(old_trace)
        finally:
            _stdout_local.sink = None
            _stderr_local.sink = None
            stdout.close()
            stderr.close()
    except KeyboardInterrupt as e:
        reason = str(e) or ""
        if s.get("cancelled"):
            result["cancelled"] = True
            result["exitCode"] = 130
            err.write("\n[已取消] 收到取消请求，当前执行被中断\n")
        else:
            result["timedOut"] = True
            result["exitCode"] = 124
            err.write("\n[timeout] 超过 %ss 被中断（阻塞在 C 层的调用可能仍在跑）\n" % timeout_s)
    except SystemExit as e:
        try:
            result["exitCode"] = int(e.code) if e.code is not None else 0
        except Exception:
            result["exitCode"] = 1
    except BaseException:
        result["exitCode"] = 1
        err.write(traceback.format_exc())
    finally:
        if timer is not None:
            timer.cancel()
        try:
            os.chdir(old_cwd)
        except Exception:
            pass
        if added_path:
            try:
                sys.path.remove(workdir)
            except Exception:
                pass

    result["stdout"] = _truncate_output(out.getvalue(), "head")
    result["stderr"] = _truncate_output(err.getvalue(), "tail")
    return json.dumps(result, ensure_ascii=False)


def run(code, workdir, timeout_s=30):
    result = {"stdout": "", "stderr": "", "exitCode": 0, "timedOut": False}
    out = io.StringIO()
    err = io.StringIO()

    os.makedirs(workdir, exist_ok=True)
    old_cwd = os.getcwd()
    added_path = False
    timer = None

    try:
        os.chdir(workdir)
        if workdir not in sys.path:
            sys.path.insert(0, workdir)
            added_path = True

        if timeout_s and timeout_s > 0:
            timer = threading.Timer(timeout_s, _interrupt_main)
            timer.daemon = True
            timer.start()

        # 同样走线程级分流，避免与并发会话互相抢 sys.stdout
        _stdout_local.sink = out
        _stderr_local.sink = err
        try:
            exec(
                compile(code, os.path.join(workdir, "main.py"), "exec"),
                {"__name__": "__main__", "__file__": os.path.join(workdir, "main.py")},
            )
        finally:
            _stdout_local.sink = None
            _stderr_local.sink = None
    except KeyboardInterrupt:
        result["timedOut"] = True
        result["exitCode"] = 124
        err.write("\n[timeout] 超过 %ss 被中断（阻塞在 C 层的调用可能仍在跑）\n" % timeout_s)
    except SystemExit as e:
        try:
            result["exitCode"] = int(e.code) if e.code is not None else 0
        except Exception:
            result["exitCode"] = 1
    except BaseException:
        result["exitCode"] = 1
        err.write(traceback.format_exc())
    finally:
        if timer is not None:
            timer.cancel()
        try:
            os.chdir(old_cwd)
        except Exception:
            pass
        if added_path:
            try:
                sys.path.remove(workdir)
            except Exception:
                pass

    result["stdout"] = _truncate_output(out.getvalue(), "head")
    result["stderr"] = _truncate_output(err.getvalue(), "tail")
    return json.dumps(result, ensure_ascii=False)
