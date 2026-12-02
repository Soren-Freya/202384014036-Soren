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
