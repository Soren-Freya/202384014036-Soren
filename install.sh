#!/usr/bin/env bash
# 轻译 · 一键安装并启动（macOS / Linux）
set -euo pipefail
DIR="${TRANSLATE_APP_DIR:-$HOME/translate_app}"
PORT="${PORT:-5050}"
URL="http://127.0.0.1:$PORT"
echo "→ 安装目录：$DIR"
mkdir -p "$DIR/templates"
cd "$DIR"
echo "→ 写入程序文件…"
cat > app.py <<'APP_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
简易翻译网页 —— Flask 后端（多引擎版）

特点：
  * 网页界面：左边输入、右边译文，自动识别语种，20 种语言互译
  * 四个免费引擎自动降级：腾讯翻译君 → Google → MyMemory → Lingva
    某个引擎连不上或被限流时，自动换下一个，不会直接卡死
  * 长文本按句切块翻译，再按原有换行 / 段落结构拼回
  * 兼容 macOS 上 python.org 版 Python 缺少根证书的问题
  * 内置诊断：python3 app.py --diagnose 直接打印每个引擎的真实错误

启动：
  python3 app.py                    # 默认 http://127.0.0.1:5050
  python3 app.py --diagnose         # 只做连通性诊断，不启动网页
"""

from __future__ import annotations

import argparse
import json
import os
import re
import ssl
import sys
import time
import urllib.parse
import urllib.request
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor, as_completed

from flask import Flask, jsonify, render_template, request

APP_DIR = os.path.dirname(os.path.abspath(__file__))
app = Flask(__name__, template_folder=os.path.join(APP_DIR, "templates"))
app.json.ensure_ascii = False

# ---------------------------------------------------------------- 语言表

LANG_NAMES = {
    "zh": "中文",
    "zh-TW": "繁体中文",
    "en": "英语",
    "ja": "日语",
    "ko": "韩语",
    "fr": "法语",
    "de": "德语",
    "es": "西班牙语",
    "ru": "俄语",
    "it": "意大利语",
    "pt": "葡萄牙语",
    "ar": "阿拉伯语",
    "th": "泰语",
    "vi": "越南语",
    "id": "印尼语",
    "ms": "马来语",
    "hi": "印地语",
    "nl": "荷兰语",
    "pl": "波兰语",
    "tr": "土耳其语",
}

MAX_INPUT_CHARS = 5000
CACHE_SIZE = 200

# ---------------------------------------------------------------- SSL 兼容

def _build_ssl_context(insecure: bool = False):
    """优先用 certifi 的证书包；没有就用系统默认；insecure 时不校验证书。"""
    if insecure:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx
    try:
        import certifi
        return ssl.create_default_context(cafile=certifi.where())
    except Exception:
        return ssl.create_default_context()


_CTX_OK = _build_ssl_context()
_CTX_INSECURE = _build_ssl_context(insecure=True)

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36")


class TranslateError(Exception):
    pass


def http_get(url: str, timeout: int = 12, headers=None):
    hdr = {"User-Agent": UA, "Accept": "*/*"}
    if headers:
        hdr.update(headers)
    return _open(urllib.request.Request(url, headers=hdr, method="GET"), timeout)


def http_post_json(url: str, payload, timeout: int = 12, headers=None):
    hdr = {"User-Agent": UA, "Content-Type": "application/json;charset=UTF-8",
           "Accept": "*/*"}
    if headers:
        hdr.update(headers)
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    return _open(urllib.request.Request(url, data=data, headers=hdr, method="POST"), timeout)


def _open(req, timeout):
    """发请求；如果证书校验失败（macOS 常见），自动用不校验的上下文重试一次。"""
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=_CTX_OK) as resp:
            return resp.read().decode("utf-8", "replace")
    except ssl.SSLCertVerificationError:
        with urllib.request.urlopen(req, timeout=timeout, context=_CTX_INSECURE) as resp:
            return resp.read().decode("utf-8", "replace")


# ---------------------------------------------------------------- 语言码映射

def gcode(code: str) -> str:
    """我们的语言码 -> Google / MyMemory 风格。"""
    return {"zh": "zh-CN", "zh-TW": "zh-TW"}.get(code, code)


def guess_source(text: str) -> str:
    """MyMemory 这类引擎不支持自动识别，用字符集粗略判断源语言。"""
    if re.search(r"[\u4e00-\u9fff]", text):
        return "zh-CN"
    if re.search(r"[\u3040-\u30ff]", text):
        return "ja"
    if re.search(r"[\uac00-\ud7af]", text):
        return "ko"
    if re.search(r"[\u0400-\u04ff]", text):
        return "ru"
    return "en"


# ---------------------------------------------------------------- 各引擎实现
# 每个引擎接收 (文本列表, 源语言, 目标语言)，返回 (译文列表, 识别到的源语言)

QQ_CLIENT_KEYS = [
    "browser-chrome-110.0.0-Mac OS X-10_15_7-41004d90-e5c5-4242-9b28-c1c2eb1f86bd",
    "browser-chrome-120.0.0-Windows 10-56a2b9c1-3d0e-4a71-9c7b-2f1d6a8e5c33",
]


def engine_tencent(texts, src, tgt):
    payload = {
        "header": {"fn": "auto_translation", "client_key": QQ_CLIENT_KEYS[0]},
        "type": "plain",
        "model_category": "normal",
        "source": {"lang": src if src != "auto" else "auto", "text_list": texts},
        "target": {"lang": tgt},
    }
    last = None
    for key in QQ_CLIENT_KEYS[:1]:
        payload["header"]["client_key"] = key
        try:
            body = http_post_json(
                "https://transmart.qq.com/api/imt", payload, timeout=7,
                headers={"Origin": "https://fanyi.qq.com", "Referer": "https://fanyi.qq.com/"},
            )
            data = json.loads(body)
            if data.get("header", {}).get("ret_code") == "succ":
                lines = data.get("auto_translation") or []
                if len(lines) != len(texts):
                    raise TranslateError("译文数量与原文片段数量不一致")
                return lines, data.get("src_lang") or src
            last = TranslateError("接口返回 %s" % data.get("header", {}).get("ret_code"))
        except TranslateError:
            raise
        except Exception as exc:
            last = exc
    raise TranslateError(str(last))


def engine_google(texts, src, tgt):
    out = []
    detected = src
    for text in texts:
        url = ("https://translate.googleapis.com/translate_a/single?client=gtx"
               "&sl=%s&tl=%s&dt=t&q=%s" % (
                   "auto" if src == "auto" else gcode(src), gcode(tgt),
                   urllib.parse.quote(text)))
        data = json.loads(http_get(url, timeout=7))
        if not data or not data[0]:
            raise TranslateError("Google 未返回译文")
        if src == "auto" and len(data) > 2 and isinstance(data[2], str):
            detected = data[2]
        out.append("".join(seg[0] for seg in data[0] if seg and seg[0]))
    return out, detected


def engine_mymemory(texts, src, tgt):
    out = []
    for text in texts:
        pair = "%s|%s" % (src if src != "auto" else guess_source(text), gcode(tgt))
        url = ("https://api.mymemory.translated.net/get?q=%s&langpair=%s"
               % (urllib.parse.quote(text), urllib.parse.quote(pair)))
        body = http_get(url, timeout=9)
        data = json.loads(body)
        result = (data.get("responseData") or {}).get("translatedText") or ""
        if not result:
            raise TranslateError("MyMemory 未返回译文")
        if "MYMEMORY WARNING" in result.upper():
            raise TranslateError("MyMemory 免费额度已用完")
        out.append(result)
    return out, src


LINGVA_MIRRORS = [
    "https://lingva.ml",
    "https://lingva.thedaviddelta.com",
    "https://translate.plausibility.cloud",
]


def engine_lingva(texts, src, tgt):
    sl = "auto" if src == "auto" else src.replace("-", "_")
    tl = tgt.replace("-", "_")
    last = None
    for base in LINGVA_MIRRORS:
        try:
            out = []
            for text in texts:
                url = "%s/api/v1/%s/%s/%s" % (base, sl, tl, urllib.parse.quote(text))
                data = json.loads(http_get(url, timeout=7))
                tr = (data or {}).get("translation")
                if not tr:
                    raise TranslateError("Lingva 未返回译文")
                out.append(tr)
            return out, src
        except TranslateError as exc:
            last = exc
        except Exception as exc:
            last = exc
    raise TranslateError(str(last))


ENGINES = [
    {"id": "tencent", "name": "腾讯翻译君", "max_chunk": 1000, "fn": engine_tencent,
     "note": "免费，中文网络最稳"},
    {"id": "google", "name": "Google 翻译", "max_chunk": 1000, "fn": engine_google,
     "note": "国内直连通常不通，需要代理"},
    {"id": "mymemory", "name": "MyMemory", "max_chunk": 450, "fn": engine_mymemory,
     "note": "免费按 IP 限额，每天有额度"},
    {"id": "lingva", "name": "Lingva", "max_chunk": 1000, "fn": engine_lingva,
     "note": "开源镜像，稳定性一般"},
]


# ---------------------------------------------------------------- 文本切分

_BREAK_PATTERNS = ("\n", "。", "！", "？", "；", "…", ". ", "! ", "? ", "; ", "，", ", ", "、", " ")


def _split_long_line(line: str, max_len: int):
    chunks = []
    i, n = 0, len(line)
    while i < n:
        if n - i <= max_len:
            core = line[i:]
            stripped = core.rstrip()
            chunks.append((stripped, core[len(stripped):]))
            break
        window = line[i:i + max_len]
        cut = -1
        for pat in _BREAK_PATTERNS:
            pos = window.rfind(pat)
            if pos >= int(max_len * 0.35):
                cut = pos + len(pat)
                break
        if cut <= 0:
            cut = max_len
        core = line[i:i + cut]
        stripped = core.rstrip()
        chunks.append((stripped, core[len(stripped):]))
        i += cut
    return chunks


def build_layout(text: str, max_len: int):
    layout = []
    for line in text.strip("\n").split("\n"):
        if not line.strip():
            layout.append(("blank", []))
        else:
            layout.append(("text", _split_long_line(line, max_len)))
    return layout


def render_layout(layout, translations):
    out_lines, idx = [], 0
    for kind, chunks in layout:
        if kind == "blank":
            out_lines.append("")
            continue
        buf = ""
        for _core, sep in chunks:
            buf += translations[idx] + sep
            idx += 1
        out_lines.append(buf)
    return "\n".join(out_lines)


# ---------------------------------------------------------------- 调度

# 简单的 LRU 缓存，键为 (原文, 源语言, 目标语言)
_cache: "OrderedDict[tuple, str]" = OrderedDict()
_fail_state = {}          # 引擎 id -> 最近一次失败时间，失败的引擎短时间内跳过
FAIL_COOLDOWN = 90        # 秒


def cached_translate(text, src, tgt, prefer=None):
    key = (text, src, tgt, prefer)
    if key in _cache:
        _cache.move_to_end(key)
        return _cache[key]

    order = ENGINES
    if prefer:
        order = [e for e in order if e["id"] == prefer] or ENGINES
    now = time.time()
    # 冷却期内的引擎排到后面，避免每次都等它们超时
    order = sorted(order, key=lambda e: 1 if now - _fail_state.get(e["id"], 0) < FAIL_COOLDOWN else 0)

    errors = []
    pool = ThreadPoolExecutor(max_workers=len(order))
    futures = {pool.submit(_run_engine, e, text, src, tgt): e for e in order}
    winner = None
    try:
        for fut in as_completed(futures, timeout=12):
            engine = futures[fut]
            try:
                result, detected = fut.result()
            except Exception as exc:
                _fail_state[engine["id"]] = time.time()
                if isinstance(exc, TranslateError):
                    errors.append("%s：%s" % (engine["name"], exc))
                else:
                    errors.append("%s：%s(%s)" % (engine["name"], type(exc).__name__, exc))
                continue
            # 第一个成功的结果即为答案（已按优先级排序，先到者优先）
            winner = (result, detected, engine["id"])
            break
    except TimeoutError:
        done = [engine["name"] for f, engine in futures.items() if f.done()]
        errors.append("超时：%s 在 12 秒内没有返回" % ("、".join(
            e["name"] for e in order if e["name"] not in done)) or "未知引擎")
    finally:
        pool.shutdown(wait=False, cancel_futures=True)

    if winner:
        result, detected, engine_id = winner
        _fail_state.pop(engine_id, None)
        _cache[key] = winner
        if len(_cache) > CACHE_SIZE:
            _cache.popitem(last=False)
        return winner

    raise TranslateError("所有翻译引擎都失败了 —— " + "；".join(errors))


def _run_engine(engine, text, src, tgt):
    layout = build_layout(text, engine["max_chunk"])
    cores = []
    for kind, chunks in layout:
        if kind == "text":
            cores.extend(core for core, _ in chunks if core)
    if not cores:
        return "", src
    translations, detected = engine["fn"](cores, src, tgt)
    return render_layout(layout, translations), detected


def diagnose():
    """并行跑一次真实请求，打印每个引擎的耗时和错误，方便定位卡在哪一环。"""
    print("翻译引擎诊断（源文本 Hello, how are you?）\n" + "=" * 54)
    ok_any = False

    def one(engine):
        t0 = time.time()
        try:
            out, _ = engine["fn"](["Hello, how are you?"], "auto", "zh")
            return engine, True, int((time.time() - t0) * 1000), out[0], ""
        except Exception as exc:
            return engine, False, int((time.time() - t0) * 1000), "", "%s: %s" % (
                type(exc).__name__, exc)

    pool = ThreadPoolExecutor(max_workers=len(ENGINES))
    futures = [pool.submit(one, e) for e in ENGINES]
    try:
        for fut in as_completed(futures, timeout=15):
            engine, ok, ms, sample, err = fut.result()
            if ok:
                ok_any = True
                print("[OK]   %-12s %6dms  %s" % (engine["name"], ms, sample))
            else:
                print("[FAIL] %-12s %6dms  %s" % (engine["name"], ms, err))
    except TimeoutError:
        print("[FAIL] 有引擎超过 15 秒未返回")
    finally:
        pool.shutdown(wait=False, cancel_futures=True)

    print("=" * 54)
    print("结论：" + ("至少有一个引擎可用，网页可以正常翻译"
                    if ok_any else "全部引擎都不通，请检查网络 / 代理 / 防火墙设置"))
    return ok_any


# ---------------------------------------------------------------- 路由

@app.after_request
def add_cors_headers(resp):
    resp.headers["Access-Control-Allow-Origin"] = "*"
    resp.headers["Access-Control-Allow-Headers"] = "Content-Type"
    resp.headers["Access-Control-Allow-Methods"] = "POST, GET, OPTIONS"
    return resp


@app.route("/")
def index():
    return render_template("index.html", lang_names=LANG_NAMES, max_chars=MAX_INPUT_CHARS)


@app.route("/api/translate", methods=["POST", "OPTIONS"])
def api_translate():
    if request.method == "OPTIONS":
        return ("", 204)
    data = request.get_json(silent=True) or {}
    text = (data.get("text") or "").strip()
    src = data.get("from") or "auto"
    tgt = data.get("to") or "zh"
    prefer = data.get("engine") or None

    if not text:
        return jsonify({"ok": False, "error": "请输入需要翻译的内容"}), 400
    if len(text) > MAX_INPUT_CHARS:
        return jsonify({"ok": False, "error": "文本过长，最多 %d 字" % MAX_INPUT_CHARS}), 400
    if src not in LANG_NAMES and src != "auto":
        return jsonify({"ok": False, "error": "不支持的语言"}), 400
    if tgt not in LANG_NAMES:
        return jsonify({"ok": False, "error": "不支持的语言"}), 400
    if src == tgt and src != "auto":
        return jsonify({"ok": True, "translation": text, "detected": src, "engine": "same"})

    try:
        translation, detected, engine_id = cached_translate(text, src, tgt, prefer)
        return jsonify({
            "ok": True,
            "translation": translation,
            "detected": detected,
            "detectedName": LANG_NAMES.get(detected, detected),
            "engine": engine_id,
        })
    except TranslateError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 502
    except Exception as exc:
        return jsonify({"ok": False, "error": "服务内部错误：%s" % exc}), 500


@app.route("/api/diagnose")
def api_diagnose():
    results = []
    for engine in ENGINES:
        t0 = time.time()
        try:
            out, _ = engine["fn"](["Hello, how are you?"], "auto", "zh")
            results.append({"engine": engine["name"], "ok": True,
                            "ms": int((time.time() - t0) * 1000), "sample": out[0]})
        except Exception as exc:
            results.append({"engine": engine["name"], "ok": False,
                            "ms": int((time.time() - t0) * 1000),
                            "error": "%s: %s" % (type(exc).__name__, exc)})
    return jsonify({"ok": any(r["ok"] for r in results), "results": results})


@app.route("/api/languages")
def api_languages():
    return jsonify({"ok": True, "languages": LANG_NAMES})


@app.route("/healthz")
def healthz():
    return jsonify({"ok": True, "time": time.time()})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="简易翻译网页")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", default=5050, type=int)
    parser.add_argument("--debug", action="store_true")
    parser.add_argument("--diagnose", action="store_true", help="只诊断引擎连通性，不启动网页")
    args = parser.parse_args()

    if args.diagnose:
        sys.exit(0 if diagnose() else 1)

    print("翻译网页已启动：http://%s:%d" % (args.host, args.port))
    app.run(host=args.host, port=args.port, debug=args.debug)
APP_PY_EOF

cat > templates/index.html <<'INDEX_EOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>轻译 · 网页翻译工具</title>
<style>
  :root {
    --bg: #f4f6fb; --card: #ffffff; --ink: #1b2130; --ink-soft: #6b7488;
    --line: #e6e9f2; --brand: #4c6ef5; --brand-soft: #eef2ff;
    --radius: 16px; --shadow: 0 10px 30px rgba(28, 40, 80, .08);
  }
  * { box-sizing: border-box; }
  html, body { margin: 0; height: 100%; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC",
                 "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
    background:
      radial-gradient(900px 460px at 8% -10%, #e5ecff 0%, transparent 60%),
      radial-gradient(760px 420px at 96% 0%, #f0e8ff 0%, transparent 55%),
      var(--bg);
    color: var(--ink); min-height: 100%; padding: 34px 20px 60px;
  }
  .wrap { max-width: 1120px; margin: 0 auto; }

  header.top { text-align: center; margin-bottom: 26px; }
  header.top .logo {
    display: inline-flex; align-items: center; gap: 10px;
    font-size: 26px; font-weight: 700; letter-spacing: .5px;
  }
  header.top .logo .dot {
    width: 30px; height: 30px; border-radius: 9px;
    background: linear-gradient(135deg, #4c6ef5, #8b5cf6);
    display: inline-flex; align-items: center; justify-content: center;
    color: #fff; font-size: 15px; font-weight: 800;
    box-shadow: 0 6px 16px rgba(76, 110, 245, .35);
  }
  header.top p { margin: 10px 0 0; color: var(--ink-soft); font-size: 14px; }

  .panel {
    background: var(--card); border: 1px solid var(--line);
    border-radius: var(--radius); box-shadow: var(--shadow); overflow: hidden;
  }

  .langbar {
    display: flex; align-items: center; gap: 12px; padding: 14px 18px;
    border-bottom: 1px solid var(--line);
    background: linear-gradient(180deg, #fbfcff, #f7f9ff); flex-wrap: wrap;
  }
  select {
    appearance: none; -webkit-appearance: none;
    border: 1px solid var(--line); border-radius: 10px;
    background: #fff url("data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' width='10' height='6'><path d='M0 0l5 6 5-6z' fill='%236b7488'/></svg>") no-repeat right 12px center;
    padding: 9px 34px 9px 14px; font-size: 14px; color: var(--ink);
    cursor: pointer; min-width: 148px; transition: border-color .18s;
  }
  select:focus { outline: none; border-color: var(--brand); }
  .swap {
    width: 38px; height: 38px; flex: 0 0 auto; border-radius: 50%;
    border: 1px solid var(--line); background: #fff; color: var(--brand);
    font-size: 17px; cursor: pointer; display: inline-flex;
    align-items: center; justify-content: center;
    transition: transform .25s, background .18s, box-shadow .18s;
  }
  .swap:hover { background: var(--brand-soft); box-shadow: 0 4px 14px rgba(76,110,245,.2); }
  .swap:active { transform: rotate(180deg); }
  .detect-tip {
    margin-left: auto; font-size: 13px; color: var(--ink-soft);
    background: var(--brand-soft); border-radius: 999px; padding: 6px 13px;
    opacity: 0; transition: opacity .25s;
  }
  .detect-tip.show { opacity: 1; }

  .cols { display: grid; grid-template-columns: 1fr 1fr; }
  .col { position: relative; display: flex; flex-direction: column; min-height: 340px; }
  .col + .col { border-left: 1px solid var(--line); }

  textarea, .output {
    flex: 1; width: 100%; border: 0; resize: none; padding: 22px 24px;
    font-size: 16px; line-height: 1.75; font-family: inherit;
    color: var(--ink); background: transparent;
  }
  textarea:focus { outline: none; }
  textarea::placeholder { color: #a9b1c3; }
  .output {
    overflow-y: auto; white-space: pre-wrap; word-break: break-word;
    color: #232a3b;
  }
  .output.empty, .output.busy { color: #a9b1c3; }

  .corner { position: absolute; top: 12px; right: 14px; display: flex; gap: 6px; }
  .mini {
    border: 1px solid var(--line); background: #fff; color: var(--ink-soft);
    font-size: 12px; padding: 5px 10px; border-radius: 8px; cursor: pointer;
    transition: all .15s;
  }
  .mini:hover { color: var(--brand); border-color: #c9d4ff; background: var(--brand-soft); }
  .mini.hidden { display: none; }

  .foot {
    display: flex; align-items: center; gap: 14px; flex-wrap: wrap;
    padding: 13px 18px; border-top: 1px solid var(--line); background: #fcfdff;
  }
  .count { font-size: 12.5px; color: var(--ink-soft); font-variant-numeric: tabular-nums; }
  .count b { color: var(--ink); font-weight: 600; }
  .switch {
    display: inline-flex; align-items: center; gap: 8px; font-size: 13px;
    color: var(--ink-soft); cursor: pointer; user-select: none;
  }
  .switch input { display: none; }
  .track {
    width: 38px; height: 21px; border-radius: 999px; background: #dfe4ef;
    position: relative; transition: background .2s;
  }
  .track::after {
    content: ""; position: absolute; top: 3px; left: 3px; width: 15px; height: 15px;
    border-radius: 50%; background: #fff; box-shadow: 0 1px 3px rgba(0,0,0,.2);
    transition: left .2s;
  }
  .switch input:checked + .track { background: var(--brand); }
  .switch input:checked + .track::after { left: 20px; }

  .grow { flex: 1; }
  .btn {
    border: 0; border-radius: 11px; padding: 11px 26px; font-size: 14.5px;
    font-weight: 600; cursor: pointer; font-family: inherit; transition: all .18s;
  }
  .btn.primary {
    color: #fff; background: linear-gradient(135deg, #4c6ef5, #7c5cf5);
    box-shadow: 0 8px 20px rgba(76,110,245,.32);
  }
  .btn.primary:hover { filter: brightness(1.05); transform: translateY(-1px); }
  .btn.primary:disabled { opacity: .6; cursor: not-allowed; transform: none; box-shadow: none; }
  .btn.ghost { background: #fff; border: 1px solid var(--line); color: var(--ink-soft); }
  .btn.ghost:hover { color: var(--brand); border-color: #c9d4ff; }

  .hint { margin: 14px 0 0; text-align: center; font-size: 12.5px; color: #98a1b5; }
  kbd {
    background: #fff; border: 1px solid var(--line); border-bottom-width: 2px;
    border-radius: 5px; padding: 1px 6px; font-size: 11.5px;
    font-family: inherit; color: var(--ink-soft);
  }

  #toast {
    position: fixed; left: 50%; bottom: 36px; transform: translate(-50%, 18px);
    background: #212a3d; color: #fff; font-size: 13.5px; padding: 10px 20px;
    border-radius: 10px; opacity: 0; transition: all .25s; pointer-events: none;
    max-width: 84vw; box-shadow: 0 10px 28px rgba(20,28,50,.28);
  }
  #toast.show { opacity: 1; transform: translate(-50%, 0); }
  #toast.err { background: #c0392b; }

  .notice {
    padding: 11px 18px; font-size: 13px; line-height: 1.6;
    background: #fff8e6; color: #8a5b00; border-bottom: 1px solid #f2dfae;
  }
  .notice b { font-weight: 600; }

  @media (max-width: 820px) {
    body { padding: 20px 12px 40px; }
    .cols { grid-template-columns: 1fr; }
    .col { min-height: 210px; }
    .col + .col { border-left: 0; border-top: 1px solid var(--line); }
    .detect-tip { margin-left: 0; }
    header.top .logo { font-size: 22px; }
  }
</style>
</head>
<body>
<div class="wrap">
  <header class="top">
    <div class="logo"><span class="dot">译</span>轻译</div>
    <p>输入文字，即时得到译文 · 支持自动识别语种与 20 种语言互译</p>
  </header>

  <div class="panel">
    <div class="notice" id="notice" hidden></div>
    <div class="langbar">
      <select id="from">
        <option value="auto">自动检测</option>
        {% for code, name in lang_names.items() %}
        <option value="{{ code }}">{{ name }}</option>
        {% endfor %}
      </select>
      <button class="swap" id="swap" title="互换语言">⇄</button>
      <select id="to">
        {% for code, name in lang_names.items() %}
        <option value="{{ code }}"{% if code == 'zh' %} selected{% endif %}>{{ name }}</option>
        {% endfor %}
      </select>
      <span class="detect-tip" id="detectTip"></span>
      <button class="mini" id="diagBtn" title="测试各翻译引擎是否可用">诊断</button>
    </div>

    <div class="cols">
      <div class="col">
        <div class="corner">
          <button class="mini" id="clearBtn">清空</button>
        </div>
        <textarea id="input" maxlength="{{ max_chars }}"
          placeholder="在这里粘贴或输入要翻译的文字……&#10;支持中文、英语、日语、法语等，长文本会自动分段处理。"></textarea>
      </div>
      <div class="col">
        <div class="corner">
          <button class="mini hidden" id="copyBtn">复制</button>
        </div>
        <div class="output empty" id="output">译文会显示在这里</div>
      </div>
    </div>

    <div class="foot">
      <span class="count"><b id="charCount">0</b> / {{ max_chars }}</span>
      <label class="switch">
        <input type="checkbox" id="autoMode">
        <span class="track"></span> 停止输入后自动翻译
      </label>
      <span class="grow"></span>
      <button class="btn ghost" id="sampleBtn">示例</button>
      <button class="btn primary" id="goBtn">翻译</button>
    </div>
  </div>

  <p class="hint">快捷键 <kbd>Ctrl</kbd> + <kbd>Enter</kbd> 翻译 · <kbd>Esc</kbd> 清空输入</p>
</div>

<div id="toast"></div>

<script>
const inputEl = document.getElementById('input');
const outputEl = document.getElementById('output');
const fromEl = document.getElementById('from');
const toEl = document.getElementById('to');
const charCount = document.getElementById('charCount');
const goBtn = document.getElementById('goBtn');
const clearBtn = document.getElementById('clearBtn');
const copyBtn = document.getElementById('copyBtn');
const sampleBtn = document.getElementById('sampleBtn');
const swapBtn = document.getElementById('swap');
const autoMode = document.getElementById('autoMode');
const detectTip = document.getElementById('detectTip');
const toastEl = document.getElementById('toast');
const diagBtn = document.getElementById('diagBtn');

const PLACEHOLDER = '译文会显示在这里';

/* ---------- 后端地址解析 ----------
   正常通过 http://127.0.0.1:5050 打开时用同源地址；
   如果用户直接双击 html 文件（file://），则依次尝试本地几个常见端口。 */
const IS_FILE = location.protocol === 'file:';
const CANDIDATE_PORTS = [5050, 5051, 5052, 5000];
let apiBase = IS_FILE ? null : '';   // null 表示尚未确定；'' 表示同源

function showNotice(html) {
  const n = document.getElementById('notice');
  n.innerHTML = html;
  n.hidden = false;
}

function hideNotice() {
  const n = document.getElementById('notice');
  if (!IS_FILE) n.hidden = true;
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, c => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
  })[c]);
}

const ENGINE_NAMES = {
  tencent: '腾讯翻译君', google: 'Google', mymemory: 'MyMemory', lingva: 'Lingva'
};

if (IS_FILE) {
  showNotice('<b>当前是直接打开了本地文件。</b> 翻译请求会发往本机 <b>5050 / 5051</b> 端口上运行的服务，' +
             '请确认终端窗口里的程序还在运行；更推荐直接访问终端提示的地址（如 http://127.0.0.1:5050）来打开页面。');
}

async function fetchTranslate(payload) {
  const candidates = apiBase !== null
    ? [apiBase]
    : CANDIDATE_PORTS.map(p => 'http://127.0.0.1:' + p);

  let lastErr = null;
  for (const base of candidates) {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), 25000);
    try {
      const resp = await fetch(base + '/api/translate', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
        signal: ctrl.signal
      });
      clearTimeout(timer);
      apiBase = base;
      const data = await resp.json().catch(() => ({
        ok: false,
        error: '服务器返回的不是 JSON（HTTP ' + resp.status + '）'
      }));
      return { resp, data };
    } catch (err) {
      clearTimeout(timer);
      lastErr = err;
    }
  }
  throw lastErr || new Error('无法连接到本地服务');
}
const SAMPLE = `Translation is not just about words — it is about meaning.

好的翻译会保留原文的语气和节奏，而不是逐字硬搬。它让读者几乎感觉不到语言之间存在过一道墙。`;

let toastTimer = null;
let autoTimer = null;
let seq = 0;              // 请求序号，避免旧请求覆盖新结果
let lastTranslated = '';
let detectedCode = '';    // 最近一次自动识别出的源语言代码

function toast(msg, isErr) {
  toastEl.textContent = msg;
  toastEl.className = 'show' + (isErr ? ' err' : '');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { toastEl.className = ''; }, 3200);
}

function updateCount() {
  charCount.textContent = inputEl.value.length;
  clearBtn.classList.toggle('hidden', !inputEl.value && !outputEl.textContent.trim());
}

function setOutput(text, state) {
  if (state === 'busy') {
    outputEl.className = 'output busy';
    outputEl.textContent = '正在翻译…';
  } else if (!text) {
    outputEl.className = 'output empty';
    outputEl.textContent = PLACEHOLDER;
  } else {
    outputEl.className = 'output';
    outputEl.textContent = text;
  }
  copyBtn.classList.toggle('hidden', !text || state === 'busy');
}

async function translate() {
  const text = inputEl.value.trim();
  if (!text) {
    setOutput('', 'empty');
    detectTip.className = 'detect-tip';
    toast('请先输入需要翻译的内容', true);
    inputEl.focus();
    return;
  }
  const from = fromEl.value;
  const to = toEl.value;
  const mySeq = ++seq;

  goBtn.disabled = true;
  setOutput('', 'busy');

  try {
    const { resp, data } = await fetchTranslate({ text, from, to });
    if (mySeq !== seq) return;       // 已有更新的请求
    if (!resp.ok || !data.ok) {
      setOutput('', 'empty');
      toast(data.error || ('翻译失败（HTTP ' + resp.status + '）'), true);
      if (data.error) {
        showNotice('<b>翻译失败：</b>' + escapeHtml(data.error) +
                   '<br>可以点右上角的 <b>诊断</b> 看看具体是哪个引擎不通。');
      }
      return;
    }
    lastTranslated = data.translation || '';
    setOutput(lastTranslated, 'done');
    hideNotice();
    const engineName = ENGINE_NAMES[data.engine] || '';
    if (from === 'auto' && data.detected) {
      detectedCode = data.detected;
      detectTip.textContent = '识别语种：' + (data.detectedName || data.detected) +
                              (engineName ? ' · ' + engineName : '');
      detectTip.className = 'detect-tip show';
    } else {
      detectedCode = from;
      detectTip.textContent = engineName ? '引擎：' + engineName : '';
      detectTip.className = engineName ? 'detect-tip show' : 'detect-tip';
    }
  } catch (err) {
    if (mySeq !== seq) return;
    setOutput('', 'empty');
    if (err && err.name === 'AbortError') {
      toast('翻译超时（25 秒没有收到响应），可能是网络到翻译接口不通', true);
    } else {
      toast('连不上本地服务：请确认终端里的程序还在运行，且页面地址与终端提示的端口一致', true);
    }
  } finally {
    if (mySeq === seq) goBtn.disabled = false;
    updateCount();
  }
}

inputEl.addEventListener('input', () => {
  updateCount();
  if (!autoMode.checked) return;
  clearTimeout(autoTimer);
  const text = inputEl.value.trim();
  if (!text) { setOutput('', 'empty'); return; }
  autoTimer = setTimeout(translate, 900);
});

inputEl.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) {
    e.preventDefault();
    clearTimeout(autoTimer);
    translate();
  }
});

document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape' && document.activeElement === inputEl) {
    inputEl.value = '';
    setOutput('', 'empty');
    updateCount();
  }
});

goBtn.addEventListener('click', () => { clearTimeout(autoTimer); translate(); });

clearBtn.addEventListener('click', () => {
  inputEl.value = '';
  setOutput('', 'empty');
  detectTip.className = 'detect-tip';
  updateCount();
  inputEl.focus();
});

copyBtn.addEventListener('click', async () => {
  if (!lastTranslated) return;
  try {
    await navigator.clipboard.writeText(lastTranslated);
    toast('译文已复制');
  } catch (e) {
    // 非 https / 旧浏览器兜底
    const ta = document.createElement('textarea');
    ta.value = lastTranslated;
    document.body.appendChild(ta);
    ta.select();
    document.execCommand('copy');
    document.body.removeChild(ta);
    toast('译文已复制');
  }
});

sampleBtn.addEventListener('click', () => {
  inputEl.value = SAMPLE;
  updateCount();
  translate();
});

diagBtn.addEventListener('click', async () => {
  diagBtn.disabled = true;
  diagBtn.textContent = '诊断中…';
  showNotice('正在逐个测试翻译引擎（最长约 30 秒）…');
  try {
    const base = IS_FILE ? 'http://127.0.0.1:5050' : '';
    const resp = await fetch(base + '/api/diagnose');
    const data = await resp.json();
    const rows = (data.results || []).map(r =>
      (r.ok ? '✅ ' : '❌ ') + r.engine + '（' + r.ms + 'ms）' +
      (r.ok ? '：' + escapeHtml(r.sample) : '：' + escapeHtml(r.error))
    );
    showNotice('<b>诊断结果</b><br>' + rows.join('<br>') +
      '<br><br>' + (data.ok
        ? '<b>至少一个引擎可用</b>，网页可以正常翻译。'
        : '<b>全部引擎都不通</b>：请检查网络、代理（Clash 等）或防火墙是否拦截了这些域名。'));
  } catch (e) {
    showNotice('<b>诊断请求失败：</b>连不上本地服务，请确认终端窗口里的程序还在运行。');
  } finally {
    diagBtn.disabled = false;
    diagBtn.textContent = '诊断';
  }
});

swapBtn.addEventListener('click', () => {
  const from = fromEl.value;
  const to = toEl.value;
  if (from === 'auto') {
    // 自动检测模式下：把识别出的语言（或当前目标语言）作为新的源语言
    fromEl.value = detectedCode && detectedCode !== 'auto' ? detectedCode : to;
    toEl.value = (fromEl.value === 'zh' || fromEl.value === 'zh-TW') ? 'en' : 'zh';
  } else {
    fromEl.value = to;
    toEl.value = from;
  }
  if (lastTranslated) {
    inputEl.value = lastTranslated;
    updateCount();
    translate();
  }
});

outputEl.addEventListener('click', () => {
  if (lastTranslated) {
    navigator.clipboard.writeText(lastTranslated).then(
      () => toast('译文已复制'),
      () => {}
    );
  }
});

updateCount();
</script>
</body>
</html>
INDEX_EOF

echo "→ 检查 Python…"
if ! command -v python3 >/dev/null 2>&1; then
  echo "未找到 python3。请先 brew install python，或从 python.org 安装。" >&2; exit 1
fi
PY="$(command -v python3)"
if ! "$PY" -c 'import flask' >/dev/null 2>&1; then
  echo "→ 安装 Flask（首次约十几秒）"
  if "$PY" -m venv .venv >/dev/null 2>&1 && [ -x "$DIR/.venv/bin/python" ]; then
    "$DIR/.venv/bin/python" -m pip install -q flask certifi
    PY="$DIR/.venv/bin/python"
  else
    "$PY" -m pip install -q --user flask certifi >/dev/null 2>&1 || true
    "$PY" -c 'import flask' >/dev/null 2>&1 || { echo "Flask 安装失败，请手动：python3 -m venv .venv && .venv/bin/pip install flask" >&2; exit 1; }
  fi
else
  "$PY" -c 'import certifi' >/dev/null 2>&1 || "$PY" -m pip install -q --user certifi >/dev/null 2>&1 || true
fi
echo ""
echo "→ 引擎连通性诊断（约 10 秒）…"
"$PY" app.py --diagnose || true
echo ""
if command -v lsof >/dev/null 2>&1; then
  while lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; do
    echo "→ 端口 $PORT 被占用，改用 $((PORT + 1))"
    PORT=$((PORT + 1)); URL="http://127.0.0.1:$PORT"
  done
fi
( sleep 2; if command -v open >/dev/null 2>&1; then open "$URL"; elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$URL"; fi ) >/dev/null 2>&1 &
echo "==============================================="
echo " 翻译网页已启动：$URL"
echo " 用浏览器访问该地址；关闭窗口或 Ctrl+C 停止"
echo " 页面右上角「诊断」按钮可随时查看引擎状态"
echo "==============================================="
echo ""
exec "$PY" app.py --port "$PORT" </dev/null
