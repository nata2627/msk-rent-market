#!/bin/bash
# Ежедневный прогон на Mac mini под Ubuntu — тот же порядок шагов, что в
# scripts/daily.sh, но без macOS-обвязки.
#
# Чего здесь нет и почему. Проверки питания нет: машина стоит на столе и
# питается от сети всегда, а именно батарея дважды стоила нам дня
# (04.10.2026 и 09.10.2026). caffeinate нет: Linux не усыпляет машину под
# нагрузкой. Запуска Docker Desktop нет: демон живёт в системе и
# поднимается сам. Коммита чисел README нет: репозиторий с историей
# остаётся на макбуке, здесь только рабочее зеркало кода.
#
# Весь сбор идёт в контейнере rent-collector: настоящий Chrome там уже
# установлен, а в боксе его поставить нельзя — нет sudo.
#
#   scripts/box_daily.sh              # ежедневный срез, 1-2 комнаты
#   scripts/box_daily.sh weekly       # недельный добор комнатностей 3+
#   scripts/box_daily.sh full         # полный обход, все комнатности
#   scripts/box_daily.sh narrow 2026-10-12   # за конкретную дату снимка

set -uo pipefail

# Машина живёт по UTC, а панель — по Москве. Без этого дата снимка и часы
# в журнале уехали бы на три часа, а вечерний прогон записался бы уже
# следующим днём. Пояс задаётся переменной, потому что системный сменить
# нельзя: в боксе нет sudo.
export TZ=Europe/Moscow

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 1

MODE="${1:-narrow}"
SNAPSHOT_DATE="${2:-$(date +%F)}"

IMAGE="rent-collector:latest"
PG_CONTAINER="rent_pg"

LOG_DIR="$REPO/data/logs"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/box_$(date +%Y%m%d_%H%M).log"
exec >>"$LOG" 2>&1

# Строка «готово» или «СБОЙ» несет простой хоста с прошлой строки, то
# есть за сам шаг (scripts/psi.sh).
. "$REPO/scripts/psi.sh"
psi_mark
say() {
  local tail=""
  case "$*" in *"— готово"*|*"— СБОЙ"*) tail="$(psi_since)" ;; esac
  echo "$(date +%H:%M:%S) === $*$tail"
  psi_mark
}

# Доклад наружу о сбое прогона. Отправщик сам молчит, если канал не
# настроен, и сам не падает — поэтому вызов ничем не обёрнут. Вывод
# глушится: он и так шёл бы в журнал прогона, а отправщик пишет свой.
notify() { bash "$REPO/scripts/box_notify.sh" "$@" >/dev/null 2>&1; }

# Сколько собрано по искомому сегменту за дату снимка и сколько ЦИАН
# заявил. Нужно только в сообщении о сбое: «сбой на шаге сбора» без числа
# не говорит, потерян день целиком или только его хвост.
seg_line() { bash "$REPO/scripts/box_seg.sh" "$SNAPSHOT_DATE"; }

# Удаляются только файлы журналов прогона (data/logs/box_*.log), и
# никогда данные: база живёт в отдельном томе Docker, а raw вообще только
# пополняется. Срок 60 дней — как на макбуке. Здесь это не опрятность, а
# необходимость: диск общий со вторым боксом машины, и у соседей он
# кончался трижды за сентябрь.
find "$LOG_DIR" -name 'box_*.log' -mtime +60 -delete 2>/dev/null

# Замок. Второй обход в том же профиле браузера сломал бы сессию обоим,
# поэтому прогон занимает каталог. Перед отказом ждет короткие служебные
# задачи (выгрузка витрины, ночная копия): 07.12.2026 после простоя
# машины выгрузка витрины заняла замок на секунду в ту же секунду старта,
# и ежедневный срез тихо вышел с кодом 0 без отметки добора.
# Если замок так и не освободился, кладем отметку для box_retry.sh и
# сообщаем в телеграм, чтобы день не пропал молча.
LOCK="$REPO/data/box.lock"
RETRY_DIR="$REPO/data/retry"
LOCK_WAIT_SEC="${LOCK_WAIT_SEC:-300}"
LOCK_WAIT_STEP="${LOCK_WAIT_STEP:-5}"
LOCK_WAITED=0
while ! mkdir "$LOCK" 2>/dev/null; do
  if [ "$LOCK_WAITED" -ge "$LOCK_WAIT_SEC" ]; then
    say "Предыдущий прогон ещё идёт ($LOCK, ждали ${LOCK_WAITED} с). Ставлю в добор и выхожу."
    mkdir -p "$RETRY_DIR"
    if [ "$(head -n 1 "$RETRY_DIR/$MODE" 2>/dev/null)" = "$SNAPSHOT_DATE" ]; then
      touch "$RETRY_DIR/$MODE"
    else
      echo "$SNAPSHOT_DATE" >"$RETRY_DIR/$MODE"
    fi
    notify "lock-busy-$MODE" "Прогон не смог стартовать: замок занят
$(date '+%d.%m, %H:%M')

Режим $MODE за $SNAPSHOT_DATE ждал замок ${LOCK_WAITED} с и вышел.
Поставил в очередь добора: запустится сам после освобождения замка.

Проверить: /status, /log
Если замок заклинил: /unlock"
    exit 0
  fi
  sleep "$LOCK_WAIT_STEP"
  LOCK_WAITED=$((LOCK_WAITED + LOCK_WAIT_STEP))
done
DOCKER_PID=""
PID_FILE="$REPO/data/box.pid"
echo "$$" >"$PID_FILE"
cleanup_exit() {
  rm -f "$PID_FILE" 2>/dev/null || true
  rmdir "$LOCK" 2>/dev/null || true
}
cleanup_signal() {
  # При таймауте systemd (TimeoutStartSec) или ручной остановке bash
  # получает SIGTERM: нужно остановить контейнер сбора и честно снять
  # замок, иначе он останется висеть до конца суток (13.12.2026).
  say "Получен сигнал завершения: останавливаю контейнер и снимаю замок"
  if command -v timeout >/dev/null 2>&1; then
    timeout 20 docker kill rent_collect >/dev/null 2>&1 || true
  else
    docker kill rent_collect >/dev/null 2>&1 || true
  fi
  if [ -n "$DOCKER_PID" ]; then
    kill -TERM "$DOCKER_PID" 2>/dev/null || true
    wait "$DOCKER_PID" 2>/dev/null || true
  fi
  rm -f "$PID_FILE" 2>/dev/null || true
  rmdir "$LOCK" 2>/dev/null || true
  exit 143
}
trap cleanup_exit EXIT
trap cleanup_signal TERM INT

say "Начало, режим $MODE, дата снимка $SNAPSHOT_DATE"

# База. Без неё собирать некуда, поэтому это единственная проверка,
# которая останавливает прогон целиком.
if ! docker exec "$PG_CONTAINER" pg_isready -U rent -d rent >/dev/null 2>&1; then
  say "База не отвечает, поднимаю"
  # Compose-файл в самом репозитории, поднимается только база. Раньше
  # здесь стоял ~/rent_data бокса, которого на новом SSD нет (09.11.2026).
  (cd "$REPO" && docker compose up -d postgres)
  for i in $(seq 1 24); do
    sleep 5
    docker exec "$PG_CONTAINER" pg_isready -U rent -d rent >/dev/null 2>&1 && break
    [ "$i" = 24 ] && {
      say "ОШИБКА: база так и не поднялась. Прогон отменён."
      notify db-down "База не поднялась — день не собирается
$(date '+%d.%m, %H:%M')

Прогон $MODE за $SNAPSHOT_DATE отменён: rent_pg не ответил за две минуты.

Поднять базу отсюда: /dbup"
      exit 1
    }
  done
fi
say "База отвечает"

# День уже покрыт, значит обход не нужен. С 13.10.2026 сторож в 00:00
# видит новые сутки с нулем собранного и запускает полный обход, а в 12:00
# по расписанию шел узкий срез и собирал однушки и двушки второй раз:
# корзины у полного и узкого нарезаны по-разному, и --resume их не
# узнает. Это 16 тысяч лишних снимков в сутки, около 0,12 ГБ при 12,9 ГБ
# свободного диска (замер 23.10.2026), и лишние запросы к площадке.
# Покрытие: за эту дату есть успешный прогон, а корзины нужных
# комнатностей без ошибок лежат в любом прогоне даты. Сначала считались
# только корзины самого успешного прогона, и 26.10.2026 узкий срез пошел
# второй раз: полный обход упал после однушек, а сторож добрал остаток
# продолжением, которое однушки уже пропустило. Полный обход не
# пропускается никогда: его запускает сторож, когда день не покрыт.
case "$MODE" in
  narrow) NEED_ROOMS="'1','2'"; NEED_N=2 ;;
  weekly) NEED_ROOMS="'3','4','5','6','7','9'"; NEED_N=6 ;;
  *)      NEED_ROOMS="" ;;
esac
if [ -n "$NEED_ROOMS" ]; then
  COVERED_N="$(docker exec -i "$PG_CONTAINER" psql -qtA -U rent -d rent -c \
    "select count(distinct b.rooms)
       from raw.collection_run r join raw.bucket b using (run_id)
      where r.source = 'cian' and b.error is null
        and r.snapshot_date = '$SNAPSHOT_DATE' and b.rooms in ($NEED_ROOMS)
        and exists (select 1 from raw.collection_run ok
                     where ok.source = 'cian' and ok.status = 'ok'
                       and ok.snapshot_date = '$SNAPSHOT_DATE');" \
    2>/dev/null | tr -d '[:space:]')"
  if [ "${COVERED_N:-0}" -ge "$NEED_N" ]; then
    say "Комнатности режима $MODE за $SNAPSHOT_DATE уже покрыты успешным прогоном, обход не нужен"
    exit 0
  fi
fi

# Кеш браузера растёт примерно по 200 МБ в сутки: 15.10.2026 его почистили
# до 57 МБ, через четыре дня профиль весил 828 МБ. Чистится только кеш,
# файл Cookies лежит отдельно и не страдает — в нём накопленная сессия
# площадки, без неё выдача даётся заметно хуже.
CACHE_DIR="$REPO/data/browser_profile/Default"
if [ -d "$CACHE_DIR/Cache" ]; then
  CACHE_MB=$(du -sm "$CACHE_DIR/Cache" 2>/dev/null | cut -f1)
  if [ "${CACHE_MB:-0}" -gt 300 ]; then
    rm -rf "$CACHE_DIR/Cache" "$CACHE_DIR/Code Cache"
    say "Кеш браузера разросся до ${CACHE_MB} МБ, вычищен (куки не тронуты)"
  fi
fi

# Шаги сбора и разбора идут одним запуском контейнера: браузер
# поднимается один раз на весь обход, как и на макбуке.
#
# --network host — чтобы дотянуться до базы на 127.0.0.1:5433.
# --shm-size=1g — на стандартных 64 МБ Chrome падает без внятной причины.
# --user — иначе контейнер пишет в смонтированный проект от root, и файлы
# журнала и профиля браузера потом не стереть обычным пользователем.
# HOME=/tmp — Chrome требует домашний каталог, доступный на запись, а
# домашнего каталога у подставленного пользователя внутри образа нет.
# Xvfb поднимается отдельной командой, а не обёрткой xvfb-run: обёртка на
# этой машине не завершается и оставляет контейнер висеть (11.10.2026).
# Недельный добор — это не полный обход: комнатности 1-2 собираются
# ежедневно, и повторять их раз в неделю значило бы зря удвоить запросы.
# Ровно те же коды, что в scripts/weekly.sh на макбуке.
case "$MODE" in
  weekly) COLLECT_ARGS="--mode full --rooms 3,4,5,6,7,9" ;;
  *)      COLLECT_ARGS="--mode $MODE" ;;
esac
# --resume: пропустить корзины, уже собранные за эту дату. В обычный день
# пропускать нечего и флаг ничего не меняет, а в день, когда площадка
# роняет обход раз за разом, без него очередь районов не уходит дальше
# первых двух десятков (проверено 12.10.2026).
COLLECT_ARGS="$COLLECT_ARGS --transport browser --resume --snapshot-date $SNAPSHOT_DATE"

# --memory: честное падение вместо клинча. 21.10.2026 Chrome разросся до
# 1,59 ГБ при лимите бокса в 3 ГиБ, свободной памяти осталось 307 МБ, и
# от голода перестал отвечать сам демон Docker: обход заклинил живым,
# замок остался, день чуть не потерялся целиком. С лимитом ядро убьёт
# браузер внутри контейнера, прогон упадёт с ненулевым кодом, `trap`
# снимет замок, и сторож через двадцать минут начнёт заново с `--resume`.
# Величина с запасом: честный пик браузера на выдаче — 413 МБ, разбор с
# дедупликацией 49 тысяч объявлений — 240 МБ. 1,8 ГиБ оставляет боксу
# около 900 МБ на базу и систему.
# С 09.11.2026 на новом SSD бокса нет, машина целиком наша (7,7 ГиБ, база
# около 1,5), а Chrome 157 на пробном обходе за пять минут уперся в
# 1,8 ГиБ, и страницы стали падать по таймауту. С 3 ГиБ падали вкладки
# (Page crashed). Замер памяти процессов без кеша: 2-4,2 ГиБ на обходе,
# поэтому лимит 5 ГиБ, переменная COLLECT_MEMORY. База реально занимает
# мегабайты, остальное у нее кеш, который ядро отдает.
# --memory-swap равен --memory: свопа в боксе нет вовсе, и это просто
# запрещает контейнеру рассчитывать на него.
#
# Отметка на журнале снимается до запуска, чтобы потом искать сбойный шаг
# только в строках этого прогона. Имя журнала содержит минуту, а не
# секунду, и два прогона, начатых в одну минуту, пишут в один файл: без
# отметки сбой сбора в первом из них приписался бы и второму.
LOG_MARK=$(wc -l <"$LOG")

# Освобождаем имя контейнера на случай остатка от прежнего падения.
if command -v timeout >/dev/null 2>&1; then
  timeout 20 docker rm -f rent_collect >/dev/null 2>&1 || true
else
  docker rm -f rent_collect >/dev/null 2>&1 || true
fi

# Запуск в фоне + wait, чтобы bash немедленно обработал SIGTERM/SIGINT
# через cleanup_signal, а не ждал окончания docker run до SIGKILL.
docker run --rm \
  --name rent_collect \
  --network host \
  --shm-size=1g \
  --memory="${COLLECT_MEMORY:-5g}" \
  --memory-swap="${COLLECT_MEMORY:-5g}" \
  -v "$REPO":/work \
  -w /work \
  --user "$(id -u):$(id -g)" \
  -e HOME=/tmp \
  -e TZ=Europe/Moscow \
  -e CHROME_NO_SANDBOX=1 \
  -e PYTHONUNBUFFERED=1 \
  "$IMAGE" \
  bash -c "
    set -uo pipefail
    Xvfb :99 -screen 0 1440x900x24 >/tmp/xvfb.log 2>&1 &
    sleep 3
    export DISPLAY=:99

    . /work/scripts/psi.sh
    step() {
      local name=\"\$1\"; shift
      echo \"\$(date +%H:%M:%S) === \$name\"
      psi_mark
      \"\$@\"
      # Код снимается первой же строкой: любая подстановка, включая
      # \$(date), затёрла бы его собственным кодом возврата.
      local code=\$?
      if [ \"\$code\" = 0 ]; then
        echo \"\$(date +%H:%M:%S) === \$name — готово\$(psi_since)\"
      else
        echo \"\$(date +%H:%M:%S) === \$name — СБОЙ (код \$code), иду дальше\$(psi_since)\"
        return 1
      fi
    }

    fails=0
    # Порядок не случаен: сбор первый и единственный незаменимый, всё
    # остальное пересчитывается из raw когда угодно.
    step 'Сбор'           python -m etl.collect $COLLECT_ARGS || fails=\$((fails+1))
    step 'Справочник'     python -m etl.districts            || fails=\$((fails+1))
    step 'Парки и МКАД'   python -m etl.parks                || fails=\$((fails+1))
    step 'Дедупликация'   python -m src.dedup                || fails=\$((fails+1))

    echo \"\$(date +%H:%M:%S) === Сбоев: \$fails\"
    exit \$fails
  " &
DOCKER_PID=$!
wait "$DOCKER_PID"
FAILS=$?
DOCKER_PID=""

# Витрины строит dbt в своем контейнере (scripts/box_marts.sh), а не
# marts.refresh_all() внутри контейнера сбора: с 27.10.2026 определения
# витрин и тесты к ним живут в dbt/models/marts. Шаг пишет в журнал те же
# строки «=== Витрины», что и шаги в контейнере, по ним смотрит /log.
say "Витрины"
# В журнал только итог dbt и ошибки: построчный отчет о 40 моделях и
# тестах каждый день топил бы в себе сбор.
MARTS_OUT="$("$REPO/scripts/box_marts.sh" 2>&1)"
MARTS_CODE=$?
printf '%s\n' "$MARTS_OUT" | grep -E 'Done\.|ERROR|FAIL|WARN ' || true
if [ "$MARTS_CODE" = 0 ]; then
  say "Витрины — готово"
else
  say "Витрины — СБОЙ, иду дальше"
  FAILS=$((FAILS + 1))
fi
# Оценки цены для /price по сегодняшней выдаче. Модель переобучается раз
# в неделю, а объявления приходят каждый день, и без пересчета вышедшее
# после воскресенья ждало оценки до следующего (src/price_model.py,
# serve). Контейнер и лимит те же, что у переобучения, а пересчет без
# обучения занимает меньше минуты.
say "Оценки цены"
if timeout 900 docker run --rm \
     --name rent_price_serve \
     --network host \
     --memory=900m --memory-swap=900m \
     -v "$REPO":/work -w /work \
     --user "$(id -u):$(id -g)" \
     -e HOME=/tmp -e TZ=Europe/Moscow -e PYTHONUNBUFFERED=1 \
     rent-price:latest \
     python -m src.price_model --serve; then
  say "Оценки цены — готово"
else
  say "Оценки цены — СБОЙ, иду дальше"
  FAILS=$((FAILS + 1))
fi
# Числа README после ежедневного среза без сбоев, с пушем на GitHub
# (решено 09.11.2026, разбор в самом скрипте). Его неудача шлет свое
# сообщение и прогон сбойным не делает: данные панели от нее не зависят.
if [ "$MODE" = narrow ] && [ "$FAILS" = 0 ]; then
  "$REPO/scripts/box_numbers.sh"
fi
say "Конец, сбоев: $FAILS"

# Доклад наружу. Сбой сбора отделён от всех прочих намеренно: сбор
# незаменим, несобранный день не вернуть, а справочник, парки,
# дедупликация и витрины пересчитываются из raw когда угодно — об этом
# стоит знать, но это не беда одного дня.
#
# Шаг сбора опознаётся по журналу, а не по коду: код у прогона один на
# все пять шагов, а имя сбойного шага пишет сам контейнер.
RUN_TAIL="$(tail -n "+$((LOG_MARK + 1))" "$LOG")"
COLLECT_FAILED=0
printf '%s\n' "$RUN_TAIL" | grep -q 'Сбор — СБОЙ' && COLLECT_FAILED=1

# raw собран, core нет (etl/collect.py, _store). Сбоем прогона это не
# считается, добор не нужен, но витрины и бот видят неполный день, пока
# core не пересобран. Причина почти всегда в самой базе: 26.11.2026 это
# была испорченная страница, починка в docs/operations.md.
CORE_LINE="$(printf '%s\n' "$RUN_TAIL" | grep 'CORE НЕ ПОЛОН' | tail -n 1 | sed 's/.*CORE НЕ ПОЛОН: //' | cut -c1-500)"
if [ -n "$CORE_LINE" ]; then
  notify core-partial "Сбор прошел, но core записан не весь
$(date '+%d.%m, %H:%M')

$CORE_LINE

Сырые данные целы. Проверить базу (make db-check) и пересобрать core из raw."
fi

# Отметка для добора (scripts/box_retry.sh): режим и дата, которые надо
# пройти еще раз с --resume, пока не кончились сутки. Повторный сбой той
# же даты только освежает время отметки, а счет попыток в ней остается:
# иначе каждый новый сбой обнулял бы предел попыток. Удачный сбор снимает
# отметку, за какую бы дату она ни стояла в этом режиме.
RETRY_DIR="$REPO/data/retry"
RETRY_FILE="$RETRY_DIR/$MODE"
if [ "$COLLECT_FAILED" = 1 ]; then
  mkdir -p "$RETRY_DIR"
  if [ "$(head -n 1 "$RETRY_FILE" 2>/dev/null)" = "$SNAPSHOT_DATE" ]; then
    touch "$RETRY_FILE"
  else
    echo "$SNAPSHOT_DATE" >"$RETRY_FILE"
  fi
elif [ -f "$RETRY_FILE" ]; then
  rm -f "$RETRY_FILE"
  if [ -n "${BOX_RETRY:-}" ]; then
    notify retry-ok "Добор после сбоя прошел
$(date '+%d.%m, %H:%M')

Режим $MODE, дата $SNAPSHOT_DATE.
Собрано по сегменту $(seg_line)."
  fi
fi

if [ "$FAILS" != 0 ]; then
  COL="$(seg_line)"
  if [ "$COLLECT_FAILED" = 1 ]; then
    # Итог обхода из журнала: «корзин 202 ... уникальных объявлений 4998».
    # Для добора 3+ это единственное число, сегмент 1-2 его не видит.
    TOTAL="$(printf '%s\n' "$RUN_TAIL" | grep 'INFO Итог:' | tail -n 1 \
      | sed -n 's/.*Итог: корзин \([0-9]*\).*уникальных объявлений \([0-9]*\).*/корзин \1, объявлений \2/p')"
    if printf '%s\n' "$RUN_TAIL" | grep -q 'Площадка закрыла доступ'; then
      # «запрос 966 за 96 мин, «Captcha...»» из сообщения сборщика: по нему
      # видно, помогают ли перерыв и темп (блоки участились с 12.11.2026).
      DETAIL="$(printf '%s\n' "$RUN_TAIL" | grep 'Площадка закрыла доступ' | tail -n 1 \
        | sed -n 's/.*закрыла доступ (HTTP [0-9]*, \(.*\))\. Сбор.*/\1/p')"
      WHY="площадка закрыла доступ${DETAIL:+, $DETAIL}"
    else
      WHY="см. /log"
    fi
    RETRY_NOTE="Доберу сам: проба площадки раз в полчаса, обход с места
обрыва, как только она откроется, до конца суток."
    # Добор 3+ не трогает сегмент 1-2, и «день под угрозой» про него
    # неправда: 15.11.2026 так выглядел сбой добора при срезе на 97%.
    if [ "$MODE" = weekly ]; then
      notify weekly-fail "Добор 3+ комнат оборван
$(date '+%d.%m, %H:%M')

Причина: $WHY. Собрано ${TOTAL:-неизвестно сколько}.
Основной срез 1-2 комнат не задет, по сегменту $COL.

$RETRY_NOTE"
    else
      notify collect-fail "Сбор упал — день под угрозой
$(date '+%d.%m, %H:%M')

Режим $MODE, дата $SNAPSHOT_DATE, сбоев $FAILS.
Причина: $WHY. Собрано по сегменту $COL.

$RETRY_NOTE
Не ждать: /catchup"
    fi
  else
    notify run-fails "Шаг после сбора упал
$(date '+%d.%m, %H:%M')

Сам сбор прошёл, по сегменту $COL.
Сбоев в прогоне $MODE за $SNAPSHOT_DATE: $FAILS.

Данные целы, пересчёт из raw не срочен. Посмотреть: /log"
  fi
fi

# Код возврата честный: он отражает число сбойных шагов, и таймер покажет
# его в journalctl.
exit "$FAILS"
