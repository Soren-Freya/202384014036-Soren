# Senior Capstone Project · 202384014036-Soren

Trine University · 网络工程专业 · 毕业设计（Senior Capstone Project）提交仓库

| 项 | 内容 |
| --- | --- |
| 学生 | 傅嵩然（Soren Fu） |
| 学号 | 202384014036 |
| 邮箱 | sfu233@my.trine.edu |
| 项目选题 | 轻译 LightTranslate：本地化网页翻译工具 |
| 技术栈 | Python 3 / Flask / 原生 HTML·CSS·JS |

## 项目简介

一个开箱即用的本地翻译网站：浏览器里左边输入、右边出译文，自动识别语种，支持 20 种语言互译。

设计的核心不是"调用某个翻译 API"，而是**在不可靠的公开接口之上做一个稳定的服务**：四个翻译引擎并行竞速、自动降级，任何一个连不上或被限流，整体功能不中断。

## 目录结构

```
.
├── README.md            本文件：课程项目说明
├── SECURITY.md          安全策略
├── LICENSE              MIT
└── translator/          项目源码
    ├── app.py           Flask 后端：引擎调度、文本切分、缓存、诊断
    ├── templates/
    │   └── index.html   单页前端（HTML + CSS + JS）
    ├── install.sh       一键安装启动脚本
    ├── requirements.txt
    └── screenshot.png   实际运行截图
```

## 快速开始

```bash
curl -fsSL https://raw.githubusercontent.com/Soren-Freya/202384014036-Soren/main/translator/install.sh | bash
```

或手动：

```bash
cd translator
pip install -r requirements.txt
python3 app.py            # 打开 http://127.0.0.1:5050
```

## 功能

- **多引擎自动降级**：腾讯翻译君 → Google → MyMemory → Lingva，四路并行竞速，先成功者胜出（最长等待约 9 秒）
- **自动识别语种**：识别结果实时显示在标题栏
- **20 种语言**：中 / 繁 / 英 / 日 / 韩 / 法 / 德 / 西 / 俄 / 意 / 葡 / 阿 / 泰 / 越 / 印尼 / 马来 / 印地 / 荷 / 波 / 土
- **长文本智能切分**：按句子边界切块翻译，再按原有换行与空行结构拼回
- **内置诊断**：页面按钮或 CLI 参数，一次看清每个引擎的耗时与错误
- **macOS 证书兼容**、**零 API Key**

## 技术要点

| 模块 | 做法 |
| --- | --- |
| 文本切分 | 按行拆分；过长行按 `。！？；…，,` 边界切到引擎上限；每块保留尾随分隔符 |
| 结构还原 | 翻译后按 layout 顺序消费译文，重建换行与空行 |
| 引擎调度 | 线程池 + `as_completed(timeout=12)` 取首个成功结果；失败引擎进入 90 秒冷却期 |
| 容错 | 证书校验失败自动降级重试；单引擎超时不拖累整体 |
| 性能 | `(原文, 源语言, 目标语言)` 为键的 LRU 缓存，最多 200 条 |

## 接口

`POST /api/translate` → `{ "ok": true, "translation": "你好", "detected": "en", "engine": "tencent" }`

`GET /api/diagnose` → 各引擎可用性、耗时与错误样本

## 提交记录

| 提交 | 内容 |
| --- | --- |
| `ab219c8` | 初始版本：引擎竞速、20 语言、长文本还原、诊断接口 |
| `339a582` | 忽略打包产物 |
| `84f7e17` | 项目改名为 202384014036-Soren |
| `fbf2dba` | install.sh 改为从仓库拉取源文件 |
| 本次 | 按课程要求重组仓库：源码移入 `translator/`，补充 SECURITY 与课程说明 |

## License

MIT
