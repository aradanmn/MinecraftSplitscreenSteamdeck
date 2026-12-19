"""Minimal stand-in for tkinter, used only by tests/test_player_notice.sh.

Runs the panel's after() callbacks on a simulated clock (time.monotonic is
patched), applies scripted control-file changes at given simulated times, and
logs what the panel did as JSON lines to $FAKE_TK_LOG. No display needed.
Env: FAKE_TK_LOG (log path), FAKE_TK_SCRIPT (JSON list of [t, path, content|null]),
FAKE_TK_MAX_T (stop after this many simulated seconds).
"""
import json, os, time

TkVersion = 0.0
_clock = [1000.0]
time.monotonic = lambda: _clock[0]
_log = open(os.environ["FAKE_TK_LOG"], "a", encoding="utf-8")
_script = sorted(json.loads(os.environ.get("FAKE_TK_SCRIPT", "[]")), key=lambda e: e[0])
_max_t = float(os.environ.get("FAKE_TK_MAX_T", "300"))
_t0 = _clock[0]


def _emit(**kw):
    kw["t"] = round(_clock[0] - _t0, 2)
    _log.write(json.dumps(kw) + "\n")
    _log.flush()


class Tk:
    def __init__(self):
        self._queue = []
        self._dead = False

    def overrideredirect(self, flag):
        _emit(ev="overrideredirect", value=bool(flag))

    def configure(self, **kw):
        pass

    def geometry(self, g):
        _emit(ev="geometry", value=g)

    def lift(self):
        pass

    def after(self, ms, fn):
        self._queue.append((ms / 1000.0, fn))

    def destroy(self):
        self._dead = True
        _emit(ev="destroy")

    def mainloop(self):
        while self._queue and not self._dead and _clock[0] - _t0 <= _max_t:
            delay, fn = self._queue.pop(0)
            _clock[0] += delay
            while _script and _script[0][0] <= _clock[0] - _t0:
                _, path, content = _script.pop(0)
                if content is None:
                    try:
                        os.remove(path)
                    except OSError:
                        pass
                else:
                    with open(path, "w", encoding="utf-8") as f:
                        f.write(content)
            fn()
        _emit(ev="mainloop_end", dead=self._dead)


class Label:
    def __init__(self, master=None, **kw):
        pass

    def pack(self, **kw):
        pass

    def config(self, **kw):
        if "text" in kw or "fg" in kw:
            _emit(ev="label", text=kw.get("text"), fg=kw.get("fg"))
