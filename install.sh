#!/usr/bin/env bash
# Установщик скилла watch для Claude Code и/или Codex.
#
# Использование:
#   ./install.sh          — автоопределение (ставит туда, где найден Claude/Codex)
#   ./install.sh claude   — только Claude Code (~/.claude/skills)
#   ./install.sh codex    — только Codex (~/.codex/skills)
#   ./install.sh both     — в оба
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/watch"
[[ -d "$SRC" && -f "$SRC/SKILL.md" ]] || { echo "ОШИБКА: рядом нет папки watch/ со скиллом"; exit 1; }

echo "=== Установка скилла watch ==="

# --- 1. Зависимости --------------------------------------------------------
OS="$(uname -s)"
need_pkg() { ! command -v "$1" >/dev/null 2>&1; }

install_mac() {
  local pkg="$1"
  if command -v brew >/dev/null 2>&1; then
    echo ">> Ставлю $pkg через brew..."
    brew install "$pkg"
  else
    echo "!! Нет Homebrew. Установи его с https://brew.sh, потом: brew install $pkg"
    return 1
  fi
}

check_dep() {
  local pkg="$1"
  if need_pkg "$pkg"; then
    echo ">> $pkg не найден."
    if [[ "$OS" == "Darwin" ]]; then
      install_mac "$pkg" || true
    else
      echo "!! Установи $pkg вручную (Linux): apt install $pkg  /  dnf install $pkg"
    fi
  else
    echo ">> $pkg — уже есть."
  fi
}

check_dep ffmpeg
check_dep yt-dlp

# whisper — опционально (только для видео без субтитров), не ставим молча.
# Ищем так же широко, как process.sh: PATH + типичные user-каталоги (pip --user не в PATH).
find_whisper() {
  local c d
  for c in mlx_whisper whisper; do
    command -v "$c" >/dev/null 2>&1 && { command -v "$c"; return 0; }
  done
  for d in "$HOME"/Library/Python/*/bin /opt/homebrew/bin /usr/local/bin "$HOME"/.local/bin; do
    for c in mlx_whisper whisper; do
      [[ -x "$d/$c" ]] && { echo "$d/$c"; return 0; }
    done
  done
  return 1
}
if wbin="$(find_whisper)"; then
  echo ">> whisper — уже есть, транскрипция доступна ($wbin)."
else
  echo ">> whisper не найден — это НЕ обязательно (нужен только для видео без субтитров)."
  echo "   Захочешь транскрипцию — поставь одно из:"
  echo "     pip install mlx-whisper       # быстрый на Apple Silicon (Mac M-серии)"
  echo "     pip install -U openai-whisper # универсальный"
fi

# --- 2. Куда ставить скилл -------------------------------------------------
TARGET="${1:-auto}"
do_claude=false; do_codex=false
case "$TARGET" in
  claude) do_claude=true ;;
  codex)  do_codex=true ;;
  both)   do_claude=true; do_codex=true ;;
  auto)
    { [[ -d "$HOME/.claude" ]] || command -v claude >/dev/null 2>&1; } && do_claude=true
    { [[ -d "$HOME/.codex"  ]] || command -v codex  >/dev/null 2>&1; } && do_codex=true
    if ! $do_claude && ! $do_codex; then
      echo "!! Не нашёл ни Claude Code, ни Codex. Ставлю в оба на всякий случай."
      do_claude=true; do_codex=true
    fi
    ;;
  *) echo "ОШИБКА: неизвестный аргумент '$TARGET' (claude|codex|both)"; exit 1 ;;
esac

install_to() {
  local dir="$1" name="$2"
  mkdir -p "$dir"
  rm -rf "$dir/watch"
  cp -R "$SRC" "$dir/watch"
  chmod +x "$dir/watch/process.sh"
  echo ">> $name: установлено в $dir/watch"
}

$do_claude && install_to "$HOME/.claude/skills" "Claude Code"
$do_codex  && install_to "$HOME/.codex/skills"  "Codex"

echo ""
echo "=== Готово! ==="
echo "Перезапусти агента (Claude Code / Codex), затем в чате напиши:"
echo "   /watch <ссылка-на-YouTube-или-путь-к-файлу>"
