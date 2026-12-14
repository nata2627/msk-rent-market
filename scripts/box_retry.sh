#!/bin/bash
# Добор после сбоя и ранний контроль прогона:
#   1) снимает заклинивший замок обхода и сообщает в телеграм;
#   2) предупреждает, если ежедневный срез не запустился или оборвался без добора;
#   3) ждет, пока площадка снова отдаст выдачу, и продолжает оборванный обход
#      той же даты с места обрыва.
#
# Зачем.
# - 15.11.2026 недельный добор 3+ упал на 516-м запросе: площадка закрыла
#   доступ, но открыла через час. Без добора сбор стоял до следующего дня.
# - 13.12.2026 утренний срез завис в 11:13 на 38-й корзине и держал box.lock
#   почти 13 часов до ручного /unlock в 23:55. После отказа от box_watch.sh
#   заклинивший замок и незапустившийся срез никто не проверял.
#
# Чем отличается от старого сторожа box_watch.sh. Тот запускал полный обход
# сам, как только за сутки собрано меньше порога. Этот скрипт трогает
# площадку только по отметке о сбое или после разбора заклинившего обхода,
# и только в те же сутки: собранное завтра под вчерашней датой было бы
# неправдой о том, что висело вчера.
#
# Таймер rent-retry, раз в 30 минут. Проба стоит два запроса.

set -uo pipefail

export TZ=Europe/Moscow

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 1

IMAGE="rent-collector:latest"
COLLECT_CONTAINER="rent_collect"
LOCK="$REPO/data/box.lock"

# Пауза после сбоя и предел перезапусков за сутки. Через переменные,
# чтобы проверять логику, не трогая файл. Час паузы по 09.11: доступ
# вернулся примерно через час. Шесть перезапусков, потому что каждый
# стоит сотни запросов и, если площадка закрывает снова и снова, лучше
# отдать хвост дня, чем закрепить за адресом дурную славу.
PAUSE_MIN="${RETRY_PAUSE_MIN:-60}"
MAX_RUNS="${RETRY_MAX_RUNS:-6}"
# Последний час, когда еще можно начать перезапуск. Срез 1-2 комнат идет
# около двух часов, и начатый позже ушел бы за полночь, записывая
# объявления следующих суток под датой предыдущих.
LAST_HOUR="${RETRY_LAST_HOUR:-22}"

# Пороги заклинившего обхода и контроля запуска.
# 45 мин тишины в журнале текущего обхода: плановый перерыв CIAN_BREAK_MINUTES
# длится 25 мин (+ пару минут на подъем браузера), сборка витрин и оценок
# цены до 15 мин. При увеличении CIAN_BREAK_MINUTES порог поднять.
# 6 часов для любого замка без живого обхода: полная копия идет до 3 ч,
# переобучение модели цены до 1 ч.
STALE_QUIET_MIN="${RETRY_STALE_QUIET_MIN:-45}"
STALE_LOCK_H="${RETRY_LOCK_STALE_H:-6}"
# 11:30 МСК: плановый старт rent-daily в 11:00, с запасом на 5 мин ожидания
# замка и подъем базы к 11:30 срез обязан либо идти, либо уже завершиться.
DAILY_EXPECT_HHMM="${RETRY_DAILY_EXPECT_HHMM:-1130}"
MIN_UPTIME_SEC="${RETRY_MIN_UPTIME_SEC:-300}"
KILL_WAIT_SEC="${RETRY_KILL_WAIT:-5}"

RETRY_DIR="$REPO/data/retry"
LOG_DIR="$REPO/data/logs"
mkdir -p "$LOG_DIR"
RETRY_LOG="$LOG_DIR/box_retry.log"

note() { echo "$(date '+%d.%m %H:%M') $*" >>"$RETRY_LOG"; }
notify() { bash "$REPO/scripts/box_notify.sh" "$@" >/dev/null 2>&1; }
seg_line() { bash "$REPO/scripts/box_seg.sh" "$1"; }
mtime_sec() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
run_tmo() {
  local sec="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$sec" "$@"
  else
    "$@"
  fi
}
mark_retry() {
  local mode="$1" day="$2"
  mkdir -p "$RETRY_DIR"
  if [ "$(head -n 1 "$RETRY_DIR/$mode" 2>/dev/null)" = "$day" ]; then
    touch "$RETRY_DIR/$mode"
  else
    echo "$day" >"$RETRY_DIR/$mode"
  fi
}

TODAY="$(date +%F)"
DAY_SHORT="$(date '+%d.%m')"
NOW_HHMM=$(( 10#$(date +%H%M) ))
NOW_HOUR=$(( 10#$(date +%H) ))
JUST_UNLOCKED=0

# ------------------------------------------------------------------
# 1. Контроль заклинившего замка
# ------------------------------------------------------------------
# Замок box.lock держат и другие задачи (копия базы до 3 ч, модель цены
# до 1 ч, ручные правки). Быстрый разбор через STALE_QUIET_MIN минут
# включается только когда свежий незавершенный журнал box_2*.log относится
# к этому замку и молчит дольше порога; для прочих замков действует
# предел STALE_LOCK_H часов.
if [ -d "$LOCK" ]; then
  NOW="$(date +%s)"
  LOCK_MTIME="$(mtime_sec "$LOCK")"
  LOCK_AGE_MIN=$(( (NOW - LOCK_MTIME) / 60 ))
  RUN_LOG="$(ls -t "$LOG_DIR"/box_2*.log 2>/dev/null | head -n 1)"
  if [ -n "$RUN_LOG" ]; then
    LOG_MTIME="$(mtime_sec "$RUN_LOG")"
    QUIET=$(( (NOW - LOG_MTIME) / 60 ))
  else
    LOG_MTIME=0
    QUIET="$STALE_QUIET_MIN"
  fi

  RUN_ACTIVE=0
  if [ -n "$RUN_LOG" ] && [ "$LOG_MTIME" -ge $(( LOCK_MTIME - 600 )) ] \
     && ! grep -qE '=== Конец, сбоев:|уже покрыты успешным прогоном|Предыдущий прогон' "$RUN_LOG" 2>/dev/null; then
    RUN_ACTIVE=1
  fi

  STALE=0
  if [ "$RUN_ACTIVE" = 1 ] && [ "$LOCK_AGE_MIN" -ge "$STALE_QUIET_MIN" ] && [ "$QUIET" -ge "$STALE_QUIET_MIN" ]; then
    STALE=1
  elif [ "$LOCK_AGE_MIN" -ge $(( STALE_LOCK_H * 60 )) ] && [ "$QUIET" -ge "$STALE_QUIET_MIN" ]; then
    STALE=1
  fi

  if [ "$STALE" = 0 ]; then
    exit 0
  fi

  note "ВНИМАНИЕ: замок держится ${LOCK_AGE_MIN} мин, журнал молчит ${QUIET} мин: обход заклинил, разбираю"
  run_tmo 20 docker kill "$COLLECT_CONTAINER" >/dev/null 2>&1 \
    || note "  демон Docker не ответил или контейнер уже остановлен, проверяю процессы"

  if [ "$KILL_WAIT_SEC" -gt 0 ]; then
    for _ in $(seq 1 12); do
      [ -d "$LOCK" ] || break
      sleep "$KILL_WAIT_SEC"
    done
  fi

  if [ -d "$LOCK" ] && [ -f "$REPO/data/box.pid" ]; then
    LOCK_PID="$(head -n 1 "$REPO/data/box.pid" 2>/dev/null | tr -dc '0-9')"
    if [ -n "$LOCK_PID" ] && [ "$LOCK_PID" != "$$" ]; then
      kill -TERM "$LOCK_PID" 2>/dev/null || true
      [ "$KILL_WAIT_SEC" -gt 0 ] && sleep "$KILL_WAIT_SEC"
    fi
  fi

  # Именно rmdir: замок обязан быть пустым каталогом. Непустой каталог
  # не трогаем, чтобы не снести ничего лишнего.
  if [ -d "$LOCK" ] && ! rmdir "$LOCK" 2>/dev/null; then
    note "ОСТАНОВКА: замок снять не удалось, обход не запускаю"
    notify lock-stuck "Замок снять не удалось: нужны руки
$(date '+%d.%m, %H:%M')

Держался ${LOCK_AGE_MIN} мин, журнал молчал ${QUIET} мин, каталог не пуст.
Пока замок стоит, обход не запускается и день теряется.

Попробовать: /unlock"
    exit 1
  fi
  rm -f "$REPO/data/box.pid" 2>/dev/null || true

  STALE_MODE=""
  STALE_DAY=""
  if [ -n "$RUN_LOG" ]; then
    STALE_MODE="$(sed -n 's/.*=== Начало, режим \([a-z]*\), дата снимка .*/\1/p' "$RUN_LOG" 2>/dev/null | tail -n 1)"
    STALE_DAY="$(sed -n 's/.*=== Начало, режим [a-z]*, дата снимка \([0-9-]*\).*/\1/p' "$RUN_LOG" 2>/dev/null | tail -n 1)"
  fi

  EXTRA_NOTE="Запустить вручную: /catchup"
  case "$STALE_MODE" in
    narrow|full|weekly)
      if [ "$STALE_DAY" = "$TODAY" ]; then
        mark_retry "$STALE_MODE" "$TODAY"
        JUST_UNLOCKED=1
        if [ "$NOW_HOUR" -lt "$LAST_HOUR" ]; then
          EXTRA_NOTE="Добор $STALE_MODE с места обрыва запущу сам. Не ждать: /catchup"
        else
          EXTRA_NOTE="Уже позже ${LAST_HOUR}:00, автодобор не начинаю. Если нужно: /catchup"
        fi
      fi
      ;;
  esac

  note "  замок снят (режим ${STALE_MODE:-неизвестен}, дата ${STALE_DAY:-неизвестна})"
  notify lock-stale "Обход заклинил: замок снят
$(date '+%d.%m, %H:%M')

Замок держался ${LOCK_AGE_MIN} мин, журнал молчал ${QUIET} мин.
Собрано по сегменту: $(seg_line "$TODAY").

$EXTRA_NOTE
Посмотреть: /status, /log"
fi

# ------------------------------------------------------------------
# 2. Снятие отметок прошлых суток
# ------------------------------------------------------------------
for f in "$RETRY_DIR"/*; do
  [ -f "$f" ] || continue
  MODE="$(basename "$f")"
  DAY="$(head -n 1 "$f")"
  [ "$DAY" = "$TODAY" ] && continue
  RUNS="$(grep -c '^run ' "$f")"
  rm -f "$f"
  note "$MODE за $DAY: сутки кончились, отметка снята (перезапусков было $RUNS)"
  notify "retry-late-$MODE" "Добор за $DAY не удался
$(date '+%d.%m, %H:%M')

Режим $MODE: сутки кончились, площадка так и не дала собрать до конца.
Перезапусков было $RUNS. По сегменту за $DAY: $(seg_line "$DAY")."
done

for f in "$RETRY_DIR"/.gaveup_*; do
  [ -f "$f" ] || continue
  [ "$(head -n 1 "$f" 2>/dev/null)" = "$TODAY" ] || rm -f "$f"
done

# ------------------------------------------------------------------
# 3. Контроль: ежедневный срез за сегодня не запустился или оборвался
# ------------------------------------------------------------------
# Если 11:30 МСК уже прошло, замок свободен, срез не стоит в очереди
# добора и не сдавался сегодня, проверяем сегодняшние журналы прогонов.
# Площадку эта проверка не трогает.
UPTIME_OK=1
if [ "$MIN_UPTIME_SEC" -gt 0 ] && [ -r /proc/uptime ]; then
  UP_SEC="$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo "$MIN_UPTIME_SEC")"
  [ "${UP_SEC:-0}" -lt "$MIN_UPTIME_SEC" ] && UPTIME_OK=0
fi

if [ "$UPTIME_OK" = 1 ] \
   && [ "$NOW_HHMM" -ge $(( 10#$DAILY_EXPECT_HHMM )) ] \
   && [ "$NOW_HOUR" -lt "$LAST_HOUR" ] \
   && [ ! -f "$RETRY_DIR/narrow" ] \
   && [ "$(head -n 1 "$RETRY_DIR/.gaveup_narrow" 2>/dev/null)" != "$TODAY" ]; then
  DAILY_STARTED=0
  DAILY_DONE=0
  while IFS= read -r lf; do
    [ -f "$lf" ] || continue
    if grep -qE "=== Начало, режим (narrow|full), дата снимка $TODAY" "$lf" 2>/dev/null; then
      DAILY_STARTED=1
      if grep -qE '=== Сбор — готово|уже покрыты успешным прогоном' "$lf" 2>/dev/null; then
        DAILY_DONE=1
        break
      fi
    fi
  done < <(ls -t "$LOG_DIR"/box_2*.log 2>/dev/null | head -n 20)

  if [ "$DAILY_DONE" = 0 ]; then
    if [ "$DAILY_STARTED" = 0 ]; then
      note "ВНИМАНИЕ: ежедневный срез за $TODAY не запустился (к $(date '+%H:%M'))"
      notify daily-missing "Ежедневный срез за $DAY_SHORT не запустился
$(date '+%d.%m, %H:%M')

Плановый старт в 11:00 прошел, обход за сегодня не начинался и в очереди добора не стоит.
По сегменту: $(seg_line "$TODAY").

Запустить вручную: /catchup
Проверить машину: /status"
    else
      note "ВНИМАНИЕ: ежедневный срез за $TODAY оборвался без отметки добора"
      notify daily-missing "Ежедневный срез за $DAY_SHORT оборвался без добора
$(date '+%d.%m, %H:%M')

Запуск за сегодня был, но сбор не закончился, замок пуст и в очереди добора задачи нет.
По сегменту: $(seg_line "$TODAY").

Догнать вручную: /catchup
Посмотреть: /log, /status"
    fi
  fi
fi

# ------------------------------------------------------------------
# 4. Добор по отметке о сбое
# ------------------------------------------------------------------
# Срез 1-2 комнат важнее добора 3+: если оборваны оба, первым идет он.
MODE=""
for m in narrow full weekly; do
  if [ -f "$RETRY_DIR/$m" ]; then MODE="$m"; break; fi
done
[ -n "$MODE" ] || exit 0
FILE="$RETRY_DIR/$MODE"

[ -d "$LOCK" ] && exit 0
[ "$NOW_HOUR" -lt "$LAST_HOUR" ] || exit 0

if [ "$JUST_UNLOCKED" = 0 ]; then
  AGE_MIN=$(( ($(date +%s) - $(mtime_sec "$FILE")) / 60 ))
  [ "$AGE_MIN" -ge "$PAUSE_MIN" ] || exit 0
fi

RUNS="$(grep -c '^run ' "$FILE")"
if [ "$RUNS" -ge "$MAX_RUNS" ]; then
  rm -f "$FILE"
  echo "$TODAY" >"$RETRY_DIR/.gaveup_$MODE"
  note "$MODE за $TODAY: $RUNS перезапусков, дальше не трогаю площадку"
  notify "retry-gaveup-$MODE" "Добор остановлен
$(date '+%d.%m, %H:%M')

Режим $MODE за $TODAY: $RUNS перезапусков, площадка закрывает снова.
По сегменту $(seg_line "$TODAY").

Если хочется еще раз вручную: /catchup"
  exit 0
fi

# Имя контейнера пробы освобождается заранее: убитая по таймауту проба
# оставляет имя занятым, и все следующие падали бы на конфликте имени.
run_tmo 20 docker rm -f rent_probe_retry >/dev/null 2>&1

# Проба та же, что у сторожа (scripts/box_probe.py), в том же профиле
# браузера, где копятся куки.
PROBE_OUT="$(run_tmo 300 docker run --rm \
  --name rent_probe_retry \
  --network host \
  --shm-size=1g \
  --memory=1024m \
  --memory-swap=1024m \
  -v "$REPO":/work \
  -w /work \
  --user "$(id -u):$(id -g)" \
  -e HOME=/tmp \
  -e TZ=Europe/Moscow \
  -e CHROME_NO_SANDBOX=1 \
  -e PYTHONUNBUFFERED=1 \
  -e PYTHONPATH=/work \
  "$IMAGE" \
  bash -c 'Xvfb :99 -screen 0 1440x900x24 >/tmp/xvfb.log 2>&1 &
           sleep 3
           DISPLAY=:99 python scripts/box_probe.py' 2>&1 | tail -n 1)"
PROBE_CODE=$?

if [ "$PROBE_CODE" != 0 ]; then
  note "$MODE за $TODAY: ${PROBE_OUT:-проба без ответа, код $PROBE_CODE}"
  exit 0
fi

echo "run $(date '+%H:%M')" >>"$FILE"
note "$MODE за $TODAY: $PROBE_OUT, перезапуск $((RUNS + 1)) из $MAX_RUNS"
BOX_RETRY=1 exec "$REPO/scripts/box_daily.sh" "$MODE" "$TODAY"
