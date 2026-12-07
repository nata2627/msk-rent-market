#!/bin/bash
# Резервная копия базы в Google Drive, зашифрованная, без временных файлов.
#
# Зачем. До 24.10.2026 копия базы была только на макбуке и снималась
# руками. Выйди Mac mini из строя, пропало бы все собранное после
# последнего ручного дампа, а пропущенный день панели не восстановить
# ничем.
#
# Что копируется.
#   full   раз в неделю полный pg_dump, хранятся два последних;
#   daily  каждую ночь сырые строки прогонов за последние три даты снимка
#          (raw.collection_run, bucket, offer_snapshot, pets_hit). Окно в
#          три дня, а не один: догон пропущенного дня пишет в прошлую дату.
# Витрины и core пересобираются из raw (etl/rebuild_core.py), поэтому
# между полными копиями хватает сырых строк. Восстановление описано в
# scripts/backup_restore.sh.
#
# Шифрование. age открытым ключом из .env (BACKUP_AGE_RECIPIENT). Закрытый
# ключ лежит только на макбуке, так что ни Mac mini, ни Google копию не
# прочтут.
#
# Диск и память. Поток идет pg_dump | age | rclone rcat прямо в облако, на
# диск Mac mini не пишется ничего: свободно около 11 ГБ, а полный дамп
# 2,4 ГБ. rclone держит в памяти один кусок загрузки, 8 МБ. pg_dump
# работает внутри контейнера базы. Берется замок обхода, вместе с обходом
# копия не идет. Сроки под timeout: полная 3 часа, ночная 30 минут.
#
# Проверка. После загрузки md5 потока сверяется с md5, который считает
# Google. Расхождение или сбой уходят тревогой через box_notify.sh.
#
#   scripts/box_backup.sh          # ночная копия, полная, если на неделе ее нет
#   scripts/box_backup.sh full     # полная прямо сейчас

set -uo pipefail
export TZ=Europe/Moscow
export PATH="$HOME/bin:$PATH"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 1

LOG_DIR="$REPO/data/logs"
STATE="$REPO/data/backup_state"
mkdir -p "$LOG_DIR" "$STATE"
LOG="$LOG_DIR/backup_$(date +%Y%m%d_%H%M).log"
exec >>"$LOG" 2>&1
say() { echo "$(date +%H:%M:%S) === $*"; }
notify() { bash "$REPO/scripts/box_notify.sh" "$@" >/dev/null 2>&1; }
find "$LOG_DIR" -name 'backup_*.log' -mtime +60 -delete 2>/dev/null

RECIPIENT="$(grep -E '^BACKUP_AGE_RECIPIENT=' "$REPO/.env" | cut -d= -f2-)"
REMOTE="${BACKUP_REMOTE:-gdrive:rent_backup}"
# Удаление мимо корзины. Иначе снятые ротацией полные лежат в корзине
# Drive еще 30 дней и занимают квоту: 18.11 корзина держала 7.7 ГБ из 15,
# и полная копия не влезла.
RC=(rclone --drive-chunk-size 8M --drive-use-trash=false --stats 0 --log-level NOTICE)

fail() {
  say "СБОЙ: $1"
  notify backup-fail "Резервная копия не сделана
$(date '+%d.%m, %H:%M')

$1. База на Mac mini цела, копия в облаке на прошлую дату."
  exit 1
}

[ -n "$RECIPIENT" ] || fail "в .env нет BACKUP_AGE_RECIPIENT"
command -v rclone >/dev/null && command -v age >/dev/null || fail "нет rclone или age в ~/bin"

TODAY="$(date +%F)"
WEEK="$(date +%G-W%V)"
MODE="${1:-auto}"
[ "$MODE" = "auto" ] && [ "$(cat "$STATE/daily" 2>/dev/null)" = "$TODAY" ] && exit 0

LOCK="$REPO/data/box.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  say "Идет обход, копия подождет следующей попытки"
  # Молчаливый выход здесь уже стоил двух ночей без копии: 25 и 26.10
  # все попытки попали в ночной обход, а тревоги не было. Если последней
  # ночной копии больше суток, об этом надо знать.
  LAST="$(cat "$STATE/daily" 2>/dev/null)"
  if [ -z "$LAST" ] || [[ "$LAST" < "$(date -d yesterday +%F)" ]]; then
    fail "обход держит замок, последняя ночная копия ${LAST:-не делалась}"
  fi
  exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# После включения машины systemd догоняет пропущенную копию сразу, а
# postgres в контейнере еще не принимает соединения: 11.11 в 21:32 так
# упала полная копия. Ждем до двух минут.
for _ in $(seq 24); do
  docker exec rent_pg pg_isready -U rent -d rent -q 2>/dev/null && break
  sleep 5
done
docker exec rent_pg pg_isready -U rent -d rent -q 2>/dev/null \
  || fail "база rent_pg не ответила за две минуты"

# Целостность базы до копии, минута чтения (scripts/db_check.sh). Порча
# страницы не отменяет копию: ночные сырые строки обычно целы и нужны
# больше всего, а полная на испорченной странице упадет сама. Тревога
# уходит из самой проверки, с таблицей и номером страницы.
if ! "$REPO/scripts/db_check.sh" --notify; then
  say "проверка целостности нашла повреждения, копия идет дальше"
fi

# Поток в облако со сверкой md5. Первый аргумент срок в секундах, он
# ставится на источник и на загрузку. pipefail ловит упавший pg_dump, а не
# только упавший rclone.
#
# Грузится в .part и получает настоящее имя только после сверки. rcat
# заливает все, что успел прочитать, и при упавшем источнике в облаке
# остается обрубок под рабочим именем: 25.11.2026 pg_dump упал на
# испорченной странице, и в full/ легли 810 МБ вместо 3 ГБ. Ротация
# оставляет две последние полные и следующей удачной копией стерла бы
# целую за 18.11, сохранив обрубок.
upload() {
  local tmo="$1" dest="$2"; shift 2
  local part="$dest.part" sum="$STATE/upload.md5"
  if ! timeout "$tmo" "$@" | age -r "$RECIPIENT" | tee >(md5sum | cut -d' ' -f1 >"$sum") \
    | timeout "$tmo" "${RC[@]}" rcat "$part"; then
    "${RC[@]}" deletefile "$part" 2>/dev/null
    return 1
  fi
  sleep 2
  local theirs
  theirs="$("${RC[@]}" md5sum "$part" | cut -d' ' -f1)"
  [ -n "$theirs" ] && [ "$theirs" = "$(cat "$sum")" ] || {
    say "md5 не сошелся: у нас $(cat "$sum"), в облаке ${theirs:-пусто}"
    "${RC[@]}" deletefile "$part" 2>/dev/null
    return 1; }
  "${RC[@]}" moveto "$part" "$dest" || return 1
  say "$dest: $("${RC[@]}" size --json "$dest" | sed 's/.*"bytes":\([0-9]*\).*/\1/') байт, md5 сошелся"
}

# Причина сбоя из журнала копии для тревоги. «Полная копия не загрузилась»
# без причины 25.11.2026 стоила 16 часов: pg_dump уже тогда упал на
# испорченной странице, а узнали об этом, только когда на ней же упал
# сбор следующего дня.
reason_since() {
  tail -n "+$(( $1 + 1 ))" "$LOG" | grep -E 'pg_dump: (error|detail)|ERROR|rclone|Failed' \
    | tail -n 2 | cut -c1-300
}

# Сырые строки одной таблицы за окно прогонов, сжатые. Отдельным bash,
# потому что timeout запускает программу, а не функцию.
RAW_ROWS='docker exec -i rent_pg psql -qtA -v ON_ERROR_STOP=1 -U rent -d rent -c "$0" | gzip -6'

if [ "$MODE" = "full" ] || { [ "$(cat "$STATE/full" 2>/dev/null)" != "$WEEK" ] && [ "$(date +%u)" -ge 3 ]; }; then
  say "Полная копия, неделя $WEEK"
  FULL_MARK=$(wc -l <"$LOG")
  # Сбой полной не отменяет ночную: 18.11 полная упала на квоте Drive, и
  # выход сразу оставил без копии и сырые строки дня. Тревога после ночной,
  # полная повторится в следующий вечер: отметки недели в state нет.
  if upload 10800 "$REMOTE/full/rent_${TODAY}.dump.age" \
    nice -n 10 docker exec -i rent_pg pg_dump -U rent -d rent -Fc -Z 6; then
    echo "$WEEK" >"$STATE/full"
    # Хранятся две последние полные. Ночные старше более старой из них не
    # нужны: восстановление начинается с полной копии.
    "${RC[@]}" lsf "$REMOTE/full" | sort | head -n -2 | while read -r old; do
      "${RC[@]}" deletefile "$REMOTE/full/$old" && say "удалена старая полная $old"
    done
    OLDEST="$("${RC[@]}" lsf "$REMOTE/full" | sort | head -1 | sed 's/rent_\(.*\)\.dump\.age/\1/')"
    "${RC[@]}" lsf --dirs-only "$REMOTE/daily" 2>/dev/null | tr -d / | while read -r d; do
      [[ "$d" < "$OLDEST" ]] && "${RC[@]}" purge "$REMOTE/daily/$d" && say "удалена старая ночная $d"
    done
  else
    FULL_FAILED=1
    FULL_WHY="$(reason_since "$FULL_MARK")"
    say "полная копия не загрузилась, иду к ночной"
  fi
fi

# Окно ночной копии — не меньше трёх дат (догон пишет в прошлую дату),
# но после простоя машины тянется до даты последней успешной ночной,
# не глубже 14 дней: простой 05-06.12.2026 иначе оставил бы 04.12 без
# копии в облаке до следующей полной.
LAST_DAILY="$(cat "$STATE/daily" 2>/dev/null || true)"
if [[ "$LAST_DAILY" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  SINCE_SQL="least(date '$TODAY' - 2, greatest(date '$LAST_DAILY', date '$TODAY' - 14))"
else
  SINCE_SQL="date '$TODAY' - 2"
fi
say "Ночная копия сырых строк до $TODAY (от трёх дней или с последней копии ${LAST_DAILY:-нет})"
RUNS="select run_id from raw.collection_run where snapshot_date >= $SINCE_SQL"
for t in collection_run bucket offer_snapshot pets_hit; do
  upload 1800 "$REMOTE/daily/$TODAY/$t.csv.gz.age" bash -o pipefail -c "$RAW_ROWS" \
    "copy (select * from raw.$t where run_id in ($RUNS)) to stdout with (format csv, header)" \
    || fail "ночная копия таблицы raw.$t не загрузилась"
done
echo "$TODAY" >"$STATE/daily"
[ -n "${FULL_FAILED:-}" ] && fail "полная копия не загрузилась, ночная загружена, подробности в $(basename "$LOG")${FULL_WHY:+

Причина:
$FULL_WHY}"
say "Готово"
exit 0
