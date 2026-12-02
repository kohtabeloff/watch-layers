#!/usr/bin/env bash
# watch — обработчик видео для скилла /watch.
# Работает и в Claude Code, и в Codex (формат SKILL.md общий).
# Подкоманды вызывает агент по инструкции из SKILL.md.
#
#   process.sh fetch      <url> <workdir>                    — метаданные + субтитры + обложка (без видео)
#   process.sh frames     <url|file> <workdir> [thr] [--keep] — кадры по сменам сцен + контакт-лист + ритм
#   process.sh listen     <url|file> <workdir> [--fast]       — разбор звука (earshot или ffmpeg)
#   process.sh transcribe <url|file> <workdir>                — транскрипция голоса через whisper
#   process.sh blueprint  <url|file> <workdir> [thr]          — полный сбор за один проход (fetch + frames + listen)
#   process.sh savevideo  <url> <workdir>                    — сохранить полный видеофайл (хорошее качество)
#
set -euo pipefail

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

FFMPEG="$(command -v ffmpeg || true)"
FFPROBE="$(command -v ffprobe || true)"
YTDLP="$(command -v yt-dlp || true)"

MAX_FRAMES=60          # верхний предел кадров, чтобы не раздувать контекст
DEFAULT_THRESHOLD=0.3  # чувствительность детектора смены сцен

die() { echo "ОШИБКА: $*" >&2; exit 1; }

# секунды (с дробью) -> HH:MM:SS
to_hms() {
  awk -v s="$1" 'BEGIN{h=int(s/3600); m=int((s%3600)/60); sec=int(s%60); printf "%02d:%02d:%02d", h, m, sec}'
}

is_url() { [[ "$1" =~ ^https?:// ]]; }

# Находим earshot в PATH или ~/.local/bin
find_earshot() {
  command -v earshot >/dev/null 2>&1 && { command -v earshot; return 0; }
  [[ -x "$HOME/.local/bin/earshot" ]] && { echo "$HOME/.local/bin/earshot"; return 0; }
  return 1
}

# Ищем whisper без привязки к конкретной машине.
# Печатает путь к бинарнику; предпочитаем mlx_whisper (быстрый на Apple Silicon).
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

# Совместимость -fps_mode (ffmpeg 6+) и -vsync (старые версии)
ffmpeg_vsync_flag() {
  local has_fps_mode
  has_fps_mode="$("$FFMPEG" -hide_banner -h full 2>/dev/null | grep -c "fps_mode" || true)"
  if [[ "${has_fps_mode:-0}" -gt 0 ]]; then
    echo "-fps_mode"
  else
    echo "-vsync"
  fi
}

# Подсчёт нарезанных кадров без падения при пустой папке
count_frames() {
  find "$1/frames" -maxdepth 1 -name 'frame_*.jpg' 2>/dev/null | wc -l | tr -d ' '
}

# Ищем уже скачанное видео в рабочей папке (чтобы не качать дважды)
find_local_work_video() {
  local wd="$1"
  ls "$wd"/video.* "$wd"/lowres.* 2>/dev/null | grep -viE '\.(json|srt|vtt|jpg|png|webp|txt|log)$' | head -1 || true
}

# ---------------------------------------------------------------------------
cmd_fetch() {
  local url="$1" wd="$2"
  [[ -n "$YTDLP" ]] || die "yt-dlp не установлен (см. install.sh или brew install yt-dlp)"
  mkdir -p "$wd"

  # Мета и обложка — отдельным вызовом, чтобы сбой субтитров (напр. 429) их не терял.
  echo ">> Забираю метаданные и обложку..."
  "$YTDLP" --skip-download --no-warnings \
    --write-info-json \
    --write-thumbnail \
    --restrict-filenames \
    -o "$wd/source.%(ext)s" \
    "$url" 2>&1 | sed 's/^/   /' || true

  # Субтитры — отдельно и терпимо к ошибкам отдельных языков (.vtt, конвертация не нужна).
  echo ">> Забираю субтитры..."
  "$YTDLP" --skip-download --no-warnings --ignore-errors \
    --write-subs --write-auto-subs \
    --sub-langs "ru.*,en.*,-live_chat" \
    --restrict-filenames \
    -o "$wd/source.%(ext)s" \
    "$url" 2>&1 | sed 's/^/   /' || true

  local info; info="$(ls "$wd"/source.info.json 2>/dev/null | head -1 || true)"
  if [[ -n "$info" ]]; then
    python3 - "$info" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(">> МЕТА")
print("   Название:", d.get("title"))
print("   Канал:   ", d.get("uploader"))
print("   Длительность, c:", d.get("duration"))
desc = (d.get("description") or "").strip()
print("   Описание:", (desc[:400] + ("…" if len(desc) > 400 else "")) if desc else "—")
PY
  fi
  local subs; subs="$(ls "$wd"/source*.vtt "$wd"/source*.srt 2>/dev/null || true)"
  if [[ -n "$subs" ]]; then
    echo ">> Субтитры найдены:"; echo "$subs" | sed 's/^/   /'
  else
    echo ">> Публичных субтитров НЕТ — понадобится транскрипция (см. transcribe)."
  fi
}

# ---------------------------------------------------------------------------
cmd_frames() {
  local src="$1" wd="$2" thr="$DEFAULT_THRESHOLD" keep=false
  shift 2
  for arg in "$@"; do
    case "$arg" in
      --keep) keep=true ;;
      *) thr="$arg" ;;
    esac
  done

  [[ -n "$FFMPEG" ]] || die "ffmpeg не установлен (см. install.sh)"
  mkdir -p "$wd/frames"
  local video="" downloaded=false

  if is_url "$src"; then
    video="$(find_local_work_video "$wd")"
    if [[ -z "$video" ]]; then
      [[ -n "$YTDLP" ]] || die "yt-dlp не установлен"
      echo ">> Скачиваю временное видео в низком качестве (360p) для нарезки кадров..."
      "$YTDLP" -f "best[height<=360]/worst" \
        --restrict-filenames \
        -o "$wd/lowres.%(ext)s" "$src" 2>&1 | sed 's/^/   /' || true
      video="$(find_local_work_video "$wd")"
      [[ -n "$video" ]] || die "не удалось скачать видео для кадров"
      downloaded=true
    fi
  else
    [[ -f "$src" ]] || die "файл не найден: $src"
    video="$src"
  fi

  local vsync_flag; vsync_flag="$(ffmpeg_vsync_flag)"
  local dur; dur="$("$FFPROBE" -v error -show_entries format=duration -of csv=p=0 "$video" 2>/dev/null || echo 0)"

  echo ">> Нарезаю кадры по сменам сцен (порог $thr)..."
  rm -f "$wd/frames/"*.jpg 2>/dev/null || true
  "$FFMPEG" -hide_banner -y -i "$video" \
    -vf "select='gt(scene,$thr)',showinfo" "$vsync_flag" vfr -qscale:v 4 \
    "$wd/frames/frame_%04d.jpg" 2> "$wd/showinfo.log" || true

  local count; count="$(count_frames "$wd")"

  # Сохраняем реальные таймкоды смен сцен до фолбэка (для замера ритма)
  grep -oE "pts_time:[0-9.]+" "$wd/showinfo.log" | sed 's/pts_time://' > "$wd/scene_times.txt" || true

  # мало сцен (статичный скринкаст) -> равномерная выборка
  if [[ "$count" -lt 5 ]]; then
    echo ">> Сцен почти нет — беру кадры равномерно по времени..."
    rm -f "$wd/frames/"*.jpg 2>/dev/null || true
    local n=24
    local interval; interval="$(awk -v d="$dur" -v n="$n" 'BEGIN{ i=d/n; if(i<1)i=1; printf "%.3f", i }')"
    "$FFMPEG" -hide_banner -y -i "$video" \
      -vf "fps=1/$interval,showinfo" -qscale:v 4 \
      "$wd/frames/frame_%04d.jpg" 2> "$wd/showinfo.log" || true
    count="$(count_frames "$wd")"
  fi

  [[ "$count" -gt 0 ]] || die "кадры не извлеклись"

  grep -oE "pts_time:[0-9.]+" "$wd/showinfo.log" | sed 's/pts_time://' > "$wd/times.txt" || true

  # Считаем статистику ритма склеек (по реальным сменам сцен scene_times.txt)
  python3 - "$dur" "$wd/scene_times.txt" "$wd/rhythm.txt" <<'PY'
import sys
from pathlib import Path

dur = float(sys.argv[1] or 0)
times_raw = Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()
times = [float(x) for x in times_raw if x.strip()]
cuts = len(times)
avg_shot = dur / (cuts + 1) if dur > 0 else 0.0
cuts_3s = sum(1 for t in times if t <= 3.0)
lines = [
    f"Длительность: {dur:.2f} с",
    f"Смен сцен (порог детектора): {cuts}",
    f"Средняя длина плана: {avg_shot:.2f} с",
    f"Склейки в первые 3 с: {cuts_3s}",
]
Path(sys.argv[3]).write_text("\n".join(lines) + "\n", encoding="utf-8")
print(">> РИТМ: " + " | ".join(lines))
PY

  local step=1
  if [[ "$count" -gt "$MAX_FRAMES" ]]; then
    step="$(awk -v c="$count" -v m="$MAX_FRAMES" 'BEGIN{print int((c+m-1)/m)}')"
    echo ">> Кадров $count — прореживаю до ~$MAX_FRAMES (каждый $step-й)."
  fi

  : > "$wd/frames_index.txt"
  local i=0 kept=0
  while IFS= read -r f; do
    i=$((i+1))
    if [[ $(( (i-1) % step )) -ne 0 ]]; then rm -f "$f"; continue; fi
    local t; t="$(sed -n "${i}p" "$wd/times.txt" 2>/dev/null || true)"
    local hms="??:??:??"; [[ -n "$t" ]] && hms="$(to_hms "$t")"
    printf "%s\t%s\n" "$hms" "$f" >> "$wd/frames_index.txt"
    kept=$((kept+1))
  done < <(ls -1 "$wd"/frames/frame_*.jpg | sort)

  # Собираем единый контакт-лист кадров (удобно смотреть ритм и стиль одним взглядом)
  local cols=6
  local rows=$(( (kept + cols - 1) / cols ))
  [[ "$rows" -lt 1 ]] && rows=1
  "$FFMPEG" -hide_banner -y -pattern_type glob -i "$wd/frames/frame_*.jpg" \
    -vf "scale=270:-1,tile=${cols}x${rows}" -frames:v 1 -qscale:v 3 \
    "$wd/contact.jpg" >/dev/null 2>&1 || true

  echo ">> Готово: $kept кадров с тайм-кодами."
  echo ">> Индекс: $wd/frames_index.txt"
  [[ -f "$wd/contact.jpg" ]] && echo ">> Контакт-лист: $wd/contact.jpg"

  if $downloaded && ! $keep && [[ -n "$video" ]]; then
    rm -f "$video"
    echo ">> Временное видео удалено."
  fi
}

# ---------------------------------------------------------------------------
cmd_listen() {
  local src="$1" wd="$2" detail="high"
  shift 2
  for arg in "$@"; do
    case "$arg" in
      --fast) detail="low" ;;
      --high) detail="high" ;;
    esac
  done

  [[ -n "$FFMPEG" ]] || die "ffmpeg не установлен (см. install.sh)"
  mkdir -p "$wd"
  local video="" temp_video=false

  if is_url "$src"; then
    video="$(find_local_work_video "$wd")"
    if [[ -z "$video" ]]; then
      [[ -n "$YTDLP" ]] || die "yt-dlp не установлен"
      echo ">> Скачиваю временное видео (360p) для разбора звука..."
      "$YTDLP" -f "best[height<=360]/worst" \
        --restrict-filenames \
        -o "$wd/lowres.%(ext)s" "$src" 2>&1 | sed 's/^/   /' || true
      video="$(find_local_work_video "$wd")"
      [[ -n "$video" ]] || die "не удалось скачать видео для анализа звука"
      temp_video=true
    fi
  else
    [[ -f "$src" ]] || die "файл не найден: $src"
    video="$src"
  fi

  local earshot_bin; earshot_bin="$(find_earshot || true)"
  if [[ -n "$earshot_bin" ]]; then
    echo ">> Слушаю дорожку через earshot (--detail $detail)..."
    if "$earshot_bin" timeline "$video" --detail "$detail" > "$wd/audio_timeline.txt" 2> "$wd/earshot.err"; then
      echo ">> Звуковая карта сохранена: $wd/audio_timeline.txt"
      head -n 8 "$wd/audio_timeline.txt" | sed 's/^/   /'
    else
      echo "!! earshot завершился с ошибкой (подробности в $wd/earshot.err) — делаю базовый замер через ffmpeg."
      earshot_bin=""
    fi
  fi

  if [[ -z "$earshot_bin" ]]; then
    echo ">> earshot не найден — снимаю базовый замер громкости и пауз через ffmpeg..."
    {
      echo "=== Базовый аудио-анализ (ffmpeg) ==="
      echo "Для распознавания музыки, звуковых эффектов и синхрона склеек установи earshot."
      echo ""
      echo "--- Громкость (ebur128) ---"
      "$FFMPEG" -hide_banner -i "$video" -af "ebur128=framelog=quiet" -f null - 2>&1 | tail -n 12 || true
      echo ""
      echo "--- Паузы / перепады (silencedetect -35dB, >=0.4s) ---"
      "$FFMPEG" -hide_banner -i "$video" -af "silencedetect=noise=-35dB:d=0.4" -f null - 2>&1 | grep -E "silence_(start|end)" || echo "Выраженных пауз тишины не найдено (плотная музыка или речь)."
    } > "$wd/audio_timeline.txt"
    echo ">> Базовый аудио-отчёт сохранён: $wd/audio_timeline.txt"
  fi

  if $temp_video && [[ -n "$video" ]]; then
    rm -f "$video"
    echo ">> Временное видео удалено."
  fi
}

# ---------------------------------------------------------------------------
cmd_transcribe() {
  local src="$1" wd="$2"
  mkdir -p "$wd"
  local audio=""

  # Если рядом уже лежит готовое audio.wav или видео, берём звук локально без повторного скачивания
  if [[ -f "$wd/audio.wav" ]]; then
    audio="$wd/audio.wav"
  else
    local existing_vid; existing_vid="$(find_local_work_video "$wd")"
    if is_url "$src" && [[ -n "$existing_vid" && -n "$FFMPEG" ]]; then
      echo ">> Извлекаю аудио из уже скачанного видео..."
      "$FFMPEG" -hide_banner -y -i "$existing_vid" -vn -ac 1 -ar 16000 "$wd/audio.wav" >/dev/null 2>&1 || true
      [[ -f "$wd/audio.wav" ]] && audio="$wd/audio.wav"
    fi
  fi

  if [[ -z "$audio" ]]; then
    if is_url "$src"; then
      [[ -n "$YTDLP" ]] || die "yt-dlp не установлен"
      echo ">> Извлекаю аудио для транскрипции..."
      "$YTDLP" -x --audio-format mp3 --restrict-filenames \
        -o "$wd/audio.%(ext)s" "$src" 2>&1 | sed 's/^/   /' || true
      audio="$(ls "$wd"/audio.mp3 2>/dev/null | head -1 || true)"
    else
      audio="$src"
    fi
  fi
  [[ -n "$audio" && -f "$audio" ]] || die "нет аудио для транскрипции"

  local wbin; wbin="$(find_whisper || true)"
  [[ -n "$wbin" ]] || die "whisper не найден. Установи: pip install mlx-whisper (Apple Silicon) или pip install -U openai-whisper"

  if [[ "$(basename "$wbin")" == mlx_whisper ]]; then
    echo ">> Транскрибирую через mlx_whisper ($wbin)..."
    local model_arg=()
    [[ -n "${WATCH_WHISPER_MODEL:-}" ]] && model_arg=(--model "$WATCH_WHISPER_MODEL")
    "$wbin" "$audio" "${model_arg[@]}" --condition-on-previous-text False --output-dir "$wd" --output-name transcript --output-format srt 2>&1 | sed 's/^/   /'
  else
    echo ">> Транскрибирую через whisper ($wbin)..."
    "$wbin" "$audio" --condition_on_previous_text False --output_dir "$wd" --output_format srt 2>&1 | sed 's/^/   /'
  fi
  echo ">> Транскрипт сохранён в $wd (*.srt)."
}

# ---------------------------------------------------------------------------
cmd_blueprint() {
  local src="$1" wd="$2" thr="${3:-$DEFAULT_THRESHOLD}"
  local fast_flag=""
  [[ "${4:-}" == "--fast" ]] && fast_flag="--fast"

  if is_url "$src"; then
    cmd_fetch "$src" "$wd"
  fi
  cmd_frames "$src" "$wd" "$thr" --keep
  cmd_listen "$src" "$wd" ${fast_flag:+"$fast_flag"}

  # Если субтитров нет — сохраняем 16кГц аудио до удаления lowres, чтобы transcribe не качал повторно
  if is_url "$src"; then
    local subs; subs="$(ls "$wd"/source*.vtt "$wd"/source*.srt 2>/dev/null || true)"
    local vid; vid="$(find_local_work_video "$wd")"
    if [[ -z "$subs" && -n "$vid" && -n "$FFMPEG" ]]; then
      "$FFMPEG" -hide_banner -y -i "$vid" -vn -ac 1 -ar 16000 "$wd/audio.wav" >/dev/null 2>&1 || true
    fi
    rm -f "$wd"/lowres.* 2>/dev/null || true
    echo ">> Временное видео удалено."
  fi
}

# ---------------------------------------------------------------------------
cmd_savevideo() {
  local url="$1" wd="$2"
  [[ -n "$YTDLP" ]] || die "yt-dlp не установлен"
  mkdir -p "$wd"
  echo ">> Сохраняю полный видеофайл в хорошем качестве..."
  "$YTDLP" -f "bv*+ba/b" --restrict-filenames \
    -o "$wd/video.%(ext)s" "$url" 2>&1 | sed 's/^/   /'
  ls -lh "$wd"/video.* 2>/dev/null | sed 's/^/   /' || true
}

# ---------------------------------------------------------------------------
[[ $# -ge 1 ]] || die "нет подкоманды (fetch|frames|listen|transcribe|blueprint|savevideo)"
sub="$1"; shift
case "$sub" in
  fetch)      [[ $# -ge 2 ]] || die "fetch <url> <workdir>";                     cmd_fetch "$@" ;;
  frames)     [[ $# -ge 2 ]] || die "frames <url|file> <workdir> [thr] [--keep]"; cmd_frames "$@" ;;
  listen)     [[ $# -ge 2 ]] || die "listen <url|file> <workdir> [--fast]";       cmd_listen "$@" ;;
  transcribe) [[ $# -ge 2 ]] || die "transcribe <url|file> <workdir>";            cmd_transcribe "$@" ;;
  blueprint)  [[ $# -ge 2 ]] || die "blueprint <url|file> <workdir> [thr] [--fast]"; cmd_blueprint "$@" ;;
  savevideo)  [[ $# -ge 2 ]] || die "savevideo <url> <workdir>";                 cmd_savevideo "$@" ;;
  *) die "неизвестная подкоманда: $sub" ;;
esac
