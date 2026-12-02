# 轻译 LightTranslate

本地网页翻译工具源码。完整说明见仓库根目录的 [README](../README.md)。

```bash
pip install -r requirements.txt
python3 app.py            # http://127.0.0.1:5050
python3 app.py --diagnose # 只诊断翻译引擎连通性
```

一键安装（会下载到 `~/translate_app` 并启动）：

```bash
curl -fsSL https://raw.githubusercontent.com/Soren-Freya/202384014036-Soren/main/translator/install.sh | bash
```

接口：

- `POST /api/translate` `{ "text": "hello", "from": "auto", "to": "zh" }`
- `GET /api/diagnose`

`max_chunk` / `MAX_INPUT_CHARS` 等上限常量在 `app.py` 顶部，按需调整。
