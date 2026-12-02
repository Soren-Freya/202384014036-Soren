#!/usr/bin/env bash
# 202384014036-Soren · 轻译 LightTranslate 一键安装启动脚本
#
# 用法：
#   bash install.sh
#   curl -fsSL https://raw.githubusercontent.com/Soren-Freya/202384014036-Soren/main/translator/install.sh | bash
#
# 可自定义： TRANSLATE_APP_DIR=~/somewhere PORT=8080 bash install.sh
set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/Soren-Freya/202384014036-Soren/main"
REPO_TGZ="https://codeload.github.com/Soren-Freya/202384014036-Soren/tar.gz/refs/heads/main"
SRC_DIR="translator"
DIR="${TRANSLATE_APP_DIR:-$HOME/translate_app}"
PORT="${PORT:-5050}"
URL="http://127.0.0.1:$PORT"

echo "→ 安装目录：$DIR"
mkdir -p "$DIR/templates"
cd "$DIR"

echo "→ 下载程序文件…"
fetch() {  # fetch <仓库内相对路径> <本地目标文件>
  if ! curl -fsSL --max-time 25 "$REPO_RAW/$1" -o "$2"; then
    echo "   raw 下载失败，改用打包下载…"
    rm -rf .pkg && mkdir -p .pkg
    curl -fsSL --max-time 40 "$REPO_TGZ" | tar -xz -C .pkg --strip-components=1
    cp ".pkg/$1" "$2"
    rm -rf .pkg
  fi
}
fetch "$SRC_DIR/app.py" app.py
fetch "$SRC_DIR/templates/index.html" templates/index.html
fetch "$SRC_DIR/requirements.txt" requirements.txt

echo "→ 检查 Python 环境…"
if ! command -v python3 >/dev/null 2>&1; then
  echo "未找到 python3。请先执行 brew install python，或从 python.org 安装。" >&2
  exit 1
fi
PY="$(command -v python3)"

if ! "$PY" -c 'import flask' >/dev/null 2>&1; then
  echo "→ 安装依赖 Flask（首次约十几秒）"
  if "$PY" -m venv .venv >/dev/null 2>&1 && [ -x "$DIR/.venv/bin/python" ]; then
    "$DIR/.venv/bin/python" -m pip install -q flask certifi
    PY="$DIR/.venv/bin/python"
  else
    "$PY" -m pip install -q --user flask certifi >/dev/null 2>&1 || true
    "$PY" -c 'import flask' >/dev/null 2>&1 || {
      echo "Flask 安装失败。可手动执行：python3 -m venv .venv && .venv/bin/pip install flask" >&2
      exit 1
    }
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

(
  sleep 2
  if command -v open >/dev/null 2>&1; then open "$URL"
  elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$URL"
  fi
) >/dev/null 2>&1 &

echo "==============================================="
echo " 翻译网页已启动：$URL"
echo " 用浏览器访问该地址；关闭窗口或 Ctrl+C 停止"
echo " 页面右上角「诊断」按钮可随时查看引擎状态"
echo "==============================================="
echo ""
exec "$PY" app.py --port "$PORT" </dev/null
