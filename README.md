# 202384014036-Soren · 轻译 LightTranslate

一个用 Python + Flask 写的本地网页翻译工具。左边输入、右边出译文，自动识别语种，支持 20 种语言互译。

`screenshot.png` 是实际运行界面。

## 特性

- **多引擎自动降级**：腾讯翻译君 → Google → MyMemory → Lingva。某个引擎连不上或被限流，自动换下一个，四个引擎并行竞速，谁先成功用谁（最长等待约 9 秒）
- **自动识别语种**：输入什么语言都能翻，识别结果直接显示在标题栏
- **20 种语言**：中 / 繁 / 英 / 日 / 韩 / 法 / 德 / 西 / 俄 / 意 / 葡 / 阿 / 泰 / 越 / 印尼 / 马来 / 印地 / 荷 / 波 / 土
- **长文本智能切分**：按句子边界切块翻译，再按原有的换行、空行结构拼回，段落不会错位
- **内置诊断**：页面右上角「诊断」按钮或 `python3 app.py --diagnose`，一次看清每个引擎的耗时与错误
- **macOS 证书兼容**：自动使用 certifi 证书包，规避 python.org 版 Python 缺少根证书导致的 HTTPS 失败
- **零 API Key**：开箱即用，不需要注册任何翻译服务

## 快速开始

一行命令搞定（自动建目录、装依赖、自检、启动并打开浏览器）：

```bash
curl -fsSL https://raw.githubusercontent.com/Soren-Freya/202384014036-Soren/main/install.sh | bash
```

或者手动：

```bash
pip install -r requirements.txt
python3 app.py            # 打开 http://127.0.0.1:5050
```

局域网内其他设备访问：

```bash
python3 app.py --host 0.0.0.0 --port 8080
```

## 使用

| 操作 | 说明 |
| --- | --- |
| `Ctrl / Cmd + Enter` | 立即翻译 |
| `Esc` | 清空输入 |
| 右侧译文区点击 | 一键复制 |
| ⇄ 按钮 | 互换源语言与目标语言 |
| 开关 | 停止输入 0.9 秒后自动翻译 |

## 接口

`POST /api/translate`

```json
{ "text": "hello", "from": "auto", "to": "zh" }
```

返回：

```json
{
  "ok": true,
  "translation": "你好",
  "detected": "en",
  "detectedName": "英语",
  "engine": "tencent"
}
```

`GET /api/diagnose` 返回四个引擎各自的可用性、耗时、错误样本。

## 结构

```
.
├── app.py                 # Flask 后端：引擎调度、文本切分、缓存、诊断
├── templates/index.html   # 单页前端（HTML + CSS + JS）
├── install.sh             # 一键安装启动脚本
├── requirements.txt
└── screenshot.png
```

## 实现说明

- **切分**：先按行拆分，过长行再按 `。！？；…，,` 等边界切到引擎的长度上限；每块保留尾随分隔符，译文按原结构拼回。
- **调度**：四个引擎并行提交到线程池，`as_completed(timeout=12)` 取第一个成功结果；连续失败的引擎进入 90 秒冷却期，避免每次都等它超时。
- **缓存**：`(原文, 源语言, 目标语言)` 为键的 LRU，最多 200 条。
- **上限**：单次输入 5000 字（`MAX_INPUT_CHARS`），引擎分块上限见 `ENGINES` 中各项 `max_chunk`。

## 已知限制

用的是各家的公开免费接口，非官方 API：高频或大批量调用可能被限流。要投入正式使用，把 `app.py` 里的引擎函数换成有道智云 / 百度翻译 / DeepL 等带 Key 的官方接口即可，前端不需要改动。

## License

MIT
