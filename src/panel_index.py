"""Индекс аренды по собственной панели как текущий замер.

    make index

Это замер, а не прогноз. Панель идет с 22.09.2026, и задача здесь в том,
чтобы честно показать, что она уже видит и чего еще не видит.

Протокол записан до расчета, вместе с правилом прогноза (src/forecast.py).

Выборка. Собственный сбор, 1 и 2 комнаты, дни с успешным прогоном, без
посуточных, дублей и выбросов по цене. Одна строка на объявление и день.

Два способа.
  chain     цепной индекс по совпавшим объявлениям: шаг между соседними
            собранными днями равен среднему ln(p_t / p_{t-1}) по
            объявлениям, бывшим в выдаче в оба дня. Пропущенный день не
            рвет цепочку, шаг просто охватывает два дня.
  hedonic   гедоническая регрессия log цены на фиктивные по дате,
            признаки квартиры (те же, что в src/hedonic.py) и
            фиксированные эффекты района. Ошибки кластерные по
            объявлению, одно объявление наблюдается много дней.

Два способа меряют разное, и это ожидаемо. Цепной видит только тех, кто
остался, и только их пересмотры цены, а пересматривают почти всегда
вниз. Гедонический видит и новые объявления, входящие по новой цене.

Что считается «плоским». Изменение гедонического индекса от первого дня
до последнего, у которого 95%-интервал накрывает ноль.

С какого месяца панель начнет различать. Месячное изменение это разность
средних за два полных месяца. Его ошибка оценивается по дневным
значениям гедонического индекса с поправкой на автокорреляцию, отсюда
минимально различимое изменение MDE = 2,8 · SE (5% и мощность 80%).
Различать панель начинает, когда MDE меньше типичного месячного
изменения по Росстату, медианы |Δ log| за последние 36 месяцев. Первая
пара полных месяцев панели это октябрь и ноябрь 2026.

Трешки (с 28.10.2026). Тот же протокол отдельным рядом, только 3
комнаты: 4+ комнат мало, и они слишком разные. День засчитывается, если
в нем успешно обойдена корзина трешек. До 12.10 полный обход шел раз в
неделю, поэтому начало ряда идет недельными шагами, и различимость
месячного изменения считается только по дневному хвосту (соседние дни
не дальше двух суток). Своего ряда у Росстата для трешек нет (в
справочнике ЕМИСС аренда только одно- и двухкомнатной), поэтому
различимость сравнивается с типичным изменением ряда 1-2к, с пометкой.

Связка с Росстатом считается только по месяцам, где у панели полный
месяц и у Росстата уже опубликовано значение. Пока таких месяцев один
или ноль, результат помечается как предварительный и выводов из него
не делается.
"""
from __future__ import annotations

import json
import logging
import math
from pathlib import Path

import numpy as np

log = logging.getLogger("panel_index")

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "results"
CURRENT_YEAR = 2026

# Дни, когда обе комнатности искомого сегмента обойдены успешным прогоном.
# Тот же смысл, что у marts.room_crawl_day: упавший прогон не доказывает
# ни присутствия, ни отсутствия.
def covered_sql(rooms) -> str:
    codes = ", ".join(f"'{r}'" for r in rooms)
    return f"""
    select r.snapshot_date
    from raw.collection_run r join raw.bucket b using (run_id)
    where r.source = 'cian' and r.status = 'ok' and b.error is null
      and b.rooms in ({codes})
    group by 1 having count(distinct b.rooms) = {len(rooms)}
"""


COVERED = covered_sql((1, 2))
SEGMENTS = {"12": (1, 2), "3": (3,)}

# Выброс по цене считается по цене наблюдения, а не по последней: та же
# формула, что is_price_outlier в marts.offer_segment.
def obs_sql(rooms) -> str:
    return OBS_TEMPLATE.format(rooms=", ".join(map(str, rooms)), covered=covered_sql(rooms))


OBS_TEMPLATE = """
    select ob.snapshot_date, ob.offer_id, ob.price::float8,
           o.total_area::float8, o.rooms_count, o.floor, o.floors_total,
           o.build_year, o.metro_walk_min, o.large_park_distance_m::float8,
           coalesce(o.inside_mkad, false), coalesce(o.is_apartments, false),
           coalesce(ob.has_furniture, false), coalesce(ob.has_washer, false),
           coalesce(ob.has_dishwasher, false), coalesce(ob.has_conditioner, false),
           coalesce(o.has_lift, false), ob.photos_count, ob.seller_type,
           o.building_material, o.district
    from core.offer_observation ob
    join core.offer o using (source, offer_id)
    left join core.offer_duplicate d using (source, offer_id)
    where ob.source = 'cian' and o.rooms_count in ({rooms})
      and ob.snapshot_date in ({covered})
      and not ob.is_daily and ob.price > 0
      and o.total_area > 0 and o.district is not null
      and o.floor is not null and o.floors_total is not null
      and coalesce(d.canonical_id, o.offer_id) = o.offer_id
      and not (ob.price < 10000 or ob.price > 5000000
               or ob.price / o.total_area not between 400 and 15000)
"""
OBS = obs_sql((1, 2))


def chain_steps(rows):
    """Шаги цепного индекса между соседними собранными днями.

    Соседний значит следующий по списку собранных, а не календарный:
    пропуск 09.10 дает шаг 08.10-10.10, и цепочка не рвется. Считается
    здесь, а не самосоединением в SQL: на полумиллионе строк планировщик
    уходил во вложенные циклы на десять минут."""
    by_day = {}
    for r in rows:
        by_day.setdefault(r[0], {})[r[1]] = math.log(r[2])
    days = sorted(by_day)
    out = []
    for prev, d in zip(days, days[1:]):
        a, b = by_day[d], by_day[prev]
        common = a.keys() & b.keys()
        g = np.array([a[k] - b[k] for k in common])
        out.append((d, prev, len(g), float(g.mean()), float(g.std(ddof=1)),
                    float((g < 0).mean()), float((g > 0).mean())))
    return out


def chain_index(steps):
    """Уровень из шагов: exp накопленной суммы средних логарифмов."""
    level, out = 0.0, []
    for d, prev, n, mean, sd, down, up in steps:
        level += mean
        out.append({"date": d.isoformat(), "prev": prev.isoformat(), "pairs": n,
                    "step_pct": round(100 * mean, 4),
                    "index": round(100 * math.exp(level), 3),
                    "share_down_pct": round(100 * down, 2),
                    "share_up_pct": round(100 * up, 2)})
    return out


# ---------------------------------------------------------------------
def _fill(values, transform=float):
    """Пропуск заполняется медианой, рядом флаг пропуска, как в hedonic."""
    present = np.array([transform(v) for v in values if v is not None], dtype=np.float64)
    med = float(np.median(present)) if present.size else 0.0
    filled = np.array([transform(v) if v is not None else med for v in values], dtype=np.float64)
    flag = np.array([v is None for v in values], dtype=np.float64)
    return filled, flag


def _cat_levels(values, base):
    levels = sorted({v for v in values if v is not None and v != base})
    has_none = any(v is None for v in values)
    return levels, has_none


def design(rows):
    """Признаки квартиры, те же по смыслу, что hedonic.controls, но
    столбцами numpy: строк здесь больше миллиона, поэтому столбцы
    записываются сразу в одну матрицу X без промежуточных копий."""
    n = len(rows)
    seller = [r[18] for r in rows]
    material = [r[19] for r in rows]
    seller_levels, seller_none = _cat_levels(seller, "realtor_based")
    mat_levels, mat_none = _cat_levels(material, "panel")
    n_cols = 19 + len(seller_levels) + int(seller_none) + len(mat_levels) + int(mat_none)
    X = np.empty((n, n_cols), dtype=np.float64)
    names = []
    j = 0

    def put(col, name):
        nonlocal j
        X[:, j] = col
        names.append(name)
        j += 1

    put(np.log(np.array([r[3] for r in rows], dtype=np.float64)), "log площадь")
    put(np.array([r[4] == 2 for r in rows], dtype=np.float64), "двухкомнатная")
    floor = np.array([r[5] for r in rows], dtype=np.float64)
    floors = np.array([r[6] for r in rows], dtype=np.float64)
    put(floor == 1, "первый этаж")
    put(floor == floors, "последний этаж")
    put(np.log(np.maximum(floors, 1)), "log этажей")
    del floor, floors

    v, f = _fill([r[7] for r in rows], lambda y: float(CURRENT_YEAR - int(y)))
    put(v, "возраст дома"); put(f, "возраст дома: нет")
    v, f = _fill([r[8] for r in rows])
    put(v, "минут до метро"); put(f, "метро: нет")
    put(np.log1p(np.array([r[9] or 0.0 for r in rows], dtype=np.float64)), "log до парка")

    for idx, name in ((10, "внутри МКАД"), (11, "апартаменты"), (12, "мебель"),
                      (13, "стиральная"), (14, "посудомойка"),
                      (15, "кондиционер"), (16, "лифт")):
        put(np.array([r[idx] for r in rows], dtype=np.float64), name)

    v, f = _fill([r[17] for r in rows])
    put(v, "фотографий"); put(f, "фото: нет")
    del v, f

    for vals, levels, has_none, prefix in (
        (seller, seller_levels, seller_none, "продавец"),
        (material, mat_levels, mat_none, "материал"),
    ):
        arr = np.array(vals, dtype=object)
        for lv in levels:
            put(arr == lv, f"{prefix}:{lv}")
        if has_none:
            put(np.array([v is None for v in vals], dtype=np.float64), f"{prefix}:нет данных")
    del seller, material

    y = np.log(np.array([r[2] for r in rows], dtype=np.float64))
    # object-массивы хранят ссылки на строки, а не широкие буферы UCS4.
    dates = np.array([r[0] for r in rows], dtype=object)
    offer = np.array([r[1] for r in rows], dtype=object)
    district = np.array([r[20] for r in rows], dtype=object)
    return y, X, names, dates, offer, district


def _demean_by_inv(a, inv, cnt, *, copy=True):
    out = np.array(a, dtype=np.float64, copy=True) if copy else np.asarray(a, dtype=np.float64)
    if out.ndim == 1:
        mean = np.bincount(inv, weights=out, minlength=cnt.size) / cnt
        out -= mean[inv]
        return out
    for j in range(out.shape[1]):
        col = out[:, j]
        mean = np.bincount(inv, weights=col, minlength=cnt.size) / cnt
        col -= mean[inv]
    return out


def demean(a, groups, *, copy=True):
    """Вычесть среднее по группе. Это поглощает фиксированные эффекты
    района (теорема Фриша-Во-Ловелла) без сотни фиктивных столбцов."""
    _, inv = np.unique(groups, return_inverse=True)
    cnt = np.bincount(inv).astype(np.float64)
    return _demean_by_inv(a, inv, cnt, copy=copy)


def cluster_ols(y, X, cluster, n_absorbed=0):
    """МНК с ошибками, кластерными по объявлению (CR1).

    n_absorbed это число поглощенных фиксированных эффектов: они съели
    степени свободы, хотя в X их нет."""
    xtx_inv = np.linalg.inv(X.T @ X)
    beta = xtx_inv @ (X.T @ y)
    u = y - X @ beta
    _, inv = np.unique(cluster, return_inverse=True)
    g = int(inv.max()) + 1
    # Суммирование по столбцам через bincount не материализует X * u целиком.
    s = np.empty((g, X.shape[1]), dtype=np.float64)
    for j in range(X.shape[1]):
        s[:, j] = np.bincount(inv, weights=X[:, j] * u, minlength=g)
    n, k = X.shape[0], X.shape[1] + n_absorbed
    vcov = xtx_inv @ (s.T @ s) @ xtx_inv * (g / (g - 1)) * ((n - 1) / (n - k))
    return beta, np.sqrt(np.diag(vcov))


def _hedonic_from_design(y, X, names, dates, offer, district, *, chunk_bytes=32 * 1024 * 1024):
    """Расчет гедонического индекса без сборки плотной матрицы дат D.

    Плотная матрица D (строки x дни) растет квадратично с длиной панели и
    на 75+ днях выбивает память 8-гигабайтной машины. Вместо нее строятся
    малые чанки (~32 МБ): первый проход копит R-фактор QR (для отбора
    линейно независимых столбцов), X'X и X'y; второй проход в порядке
    объявлений копит кластерную матрицу s's без хранения s целиком.
    """
    n = len(y)
    days, day_idx = np.unique(dates, return_inverse=True)
    day_idx = day_idx.astype(np.int32, copy=False)
    del dates
    n_days = len(days)
    m = n_days - 1
    n_per_day = np.bincount(day_idx, minlength=n_days)

    _, dist_idx = np.unique(district, return_inverse=True)
    dist_idx = dist_idx.astype(np.int32, copy=False)
    del district
    dist_cnt = np.bincount(dist_idx).astype(np.float64)
    n_districts = int(dist_cnt.size)

    _, offer_idx = np.unique(offer, return_inverse=True)
    offer_idx = offer_idx.astype(np.int32, copy=False)
    del offer
    n_offers = int(offer_idx.max()) + 1 if n else 0

    # Вычитаем средние по району на месте: X и y уже принадлежат этому расчету.
    y = _demean_by_inv(y, dist_idx, dist_cnt, copy=False)
    X = _demean_by_inv(X, dist_idx, dist_cnt, copy=False)

    # Групповые средние фиктивных по датам (районы x (дни - 1), десятки КБ).
    day_dist = np.bincount(
        dist_idx.astype(np.int64) * n_days + day_idx,
        minlength=n_districts * n_days,
    ).reshape(n_districts, n_days)
    day_means = day_dist[:, 1:] / dist_cnt[:, None]

    k = m + X.shape[1]
    chunk_size = max(k, min(50_000, chunk_bytes // max(8 * k, 1)))
    buf = np.empty((chunk_size, k), dtype=np.float64)

    def build_chunk(d_day, d_dist, x_part):
        b = len(d_day)
        xb = buf[:b] if b <= buf.shape[0] else np.empty((b, k), dtype=np.float64)
        if m:
            xb[:, :m] = -day_means[d_dist]
            nz = np.flatnonzero(d_day > 0)
            xb[nz, d_day[nz] - 1] += 1.0
        xb[:, m:] = x_part
        return xb

    # Проход 1: стриминговый QR (mode="r") + нормальные уравнения X'X, X'y.
    R = None
    xtx = np.zeros((k, k), dtype=np.float64)
    xty = np.zeros(k, dtype=np.float64)
    for start in range(0, n, chunk_size):
        stop = min(start + chunk_size, n)
        xb = build_chunk(day_idx[start:stop], dist_idx[start:stop], X[start:stop])
        R = np.linalg.qr(xb if R is None else np.vstack([R, xb]), mode="r")
        xtx += xb.T @ xb
        xty += xb.T @ y[start:stop]

    keep = np.abs(R.diagonal()) > 1e-9
    k_keep = int(keep.sum())
    xtx_inv = np.linalg.inv(xtx[np.ix_(keep, keep)])
    beta = xtx_inv @ xty[keep]

    # Проход 2: в порядке объявлений все строки одного кластера идут подряд,
    # поэтому s's накапливается батчами кластеров без матрицы s целиком.
    order = np.argsort(offer_idx, kind="mergesort").astype(np.int32, copy=False)
    offer_sorted = offer_idx[order]
    all_kept = bool(keep.all())
    meat = np.zeros((k_keep, k_keep), dtype=np.float64)

    start = 0
    while start < n:
        stop = min(start + chunk_size, n)
        while stop < n and offer_sorted[stop] == offer_sorted[stop - 1]:
            stop += 1
        idx = order[start:stop]
        xb = build_chunk(day_idx[idx], dist_idx[idx], X[idx])
        xb_k = xb if all_kept else xb[:, keep]
        u_b = y[idx] - xb_k @ beta
        xb_k *= u_b[:, None]
        c_sl = offer_sorted[start:stop]
        splits = np.empty(stop - start, dtype=bool)
        splits[0] = True
        splits[1:] = c_sl[1:] != c_sl[:-1]
        s_b = np.add.reduceat(xb_k, np.flatnonzero(splits), axis=0)
        meat += s_b.T @ s_b
        start = stop

    k_eff = k_keep + n_districts
    vcov = xtx_inv @ meat @ xtx_inv * (n_offers / (n_offers - 1)) * ((n - 1) / (n - k_eff))
    se = np.sqrt(np.diag(vcov))

    out = [{"date": days[0].isoformat(), "coef": 0.0, "se": 0.0, "index": 100.0,
            "lo95": 100.0, "hi95": 100.0, "n": int(n_per_day[0])}]
    for i, d in enumerate(days[1:]):
        b, s = float(beta[i]), float(se[i])
        out.append({"date": d.isoformat(), "coef": round(b, 6), "se": round(s, 6),
                    "index": round(100 * math.exp(b), 3),
                    "lo95": round(100 * math.exp(b - 1.96 * s), 3),
                    "hi95": round(100 * math.exp(b + 1.96 * s), 3),
                    "n": int(n_per_day[i + 1])})
    return out, {"rows": int(n), "offers": int(n_offers),
                 "districts": int(n_districts), "controls": len(names)}


def hedonic_index(rows):
    return _hedonic_from_design(*design(rows))


def detectability(series, rosstat_abs_dlog):
    """Минимально различимое месячное изменение по дневному индексу.

    Дневной шум оценивается по первым разностям: если уровень за день
    меняется медленно, разность двух соседних дней это шум, умноженный
    на корень из двух. Автокорреляция отклонений от среднего уменьшает
    число независимых дней в месяце."""
    b = np.array([p["coef"] for p in series])
    sd_day = float(np.std(np.diff(b), ddof=1) / math.sqrt(2))
    dev = b - b.mean()
    rho = float(np.corrcoef(dev[:-1], dev[1:])[0, 1]) if len(b) > 3 else 0.0
    rho = max(rho, 0.0)
    n_eff = 30 * (1 - rho) / (1 + rho)
    se_month = sd_day / math.sqrt(n_eff)
    mde = 2.8 * math.sqrt(2) * se_month
    typical = float(np.median(rosstat_abs_dlog))
    return {"sd_day_pct": round(100 * sd_day, 3), "rho1": round(rho, 3),
            "n_eff_days": round(n_eff, 1), "se_month_pct": round(100 * se_month, 3),
            "mde_pct": round(100 * mde, 3),
            "rosstat_median_abs_mom_pct": round(100 * typical, 3),
            "distinguishes": bool(mde < typical)}


def daily_tail(series, max_gap=2):
    """Хвост ряда, где соседние дни не дальше max_gap суток: недельный
    шаг начала ряда трешек раздул бы дневной шум."""
    from datetime import date
    d = [date.fromisoformat(p["date"]) for p in series]
    i = len(d) - 1
    while i > 0 and (d[i] - d[i - 1]).days <= max_gap:
        i -= 1
    return series[i:]


def rosstat_abs_dlog(conn, months=36):
    with conn.cursor() as cur:
        cur.execute("""
            select rooms, price::float8 from core.rosstat_rent
            where region = 'Москва' order by rooms, period""")
        rows = cur.fetchall()
    out = []
    for r in (1, 2):
        p = np.array([v for k, v in rows if k == r])
        out.extend(np.abs(np.diff(np.log(p)))[-months:])
    return np.array(out)


def _assemble_segment(chain, hed, meta, abs_dlog, tail_only=False) -> dict:
    first, last = hed[0], hed[-1]
    total = {"from": first["date"], "to": last["date"],
             "change_pct": round(last["index"] - 100, 3),
             "lo95_pct": round(last["lo95"] - 100, 3),
             "hi95_pct": round(last["hi95"] - 100, 3)}
    total["flat"] = total["lo95_pct"] <= 0 <= total["hi95_pct"]
    tail = daily_tail(hed) if tail_only else hed
    det = detectability(tail, abs_dlog)
    if tail_only:
        det["days_used"] = len(tail)
        det["from"] = tail[0]["date"]
    return {
        "sample": meta,
        "covered_days": len(hed),
        "chain": chain,
        "chain_total_pct": round(chain[-1]["index"] - 100, 3) if chain else None,
        "hedonic": hed,
        "hedonic_total": total,
        "detectability": det,
    }


def segment(rows, abs_dlog, tail_only=False) -> dict:
    chain = chain_index(chain_steps(rows))
    hed, meta = hedonic_index(rows)
    return _assemble_segment(chain, hed, meta, abs_dlog, tail_only=tail_only)


def _fetch_and_run(conn, rooms, abs_dlog, tail_only=False) -> dict:
    """Загрузить один сегмент, освободить сырые кортежи до регрессии."""
    with conn.cursor() as cur:
        cur.execute(obs_sql(rooms))
        rows = cur.fetchall()
    chain = chain_index(chain_steps(rows))
    designed = design(rows)
    del rows
    hed, meta = _hedonic_from_design(*designed)
    return _assemble_segment(chain, hed, meta, abs_dlog, tail_only=tail_only)


def main() -> int:
    from etl import db
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    with db.connect() as conn:
        abs_dlog = rosstat_abs_dlog(conn)
        payload = _fetch_and_run(conn, SEGMENTS["12"], abs_dlog)
        payload.update({"first_full_month_pair": ["2026-10", "2026-11"],
                        "rosstat_overlap_months": 0})
        three = _fetch_and_run(conn, SEGMENTS["3"], abs_dlog, tail_only=True)
        three["detectability"]["rosstat_series"] = "1-2 комнаты, у Росстата нет ряда трешек"
    RESULTS.mkdir(exist_ok=True)
    (RESULTS / "panel_index.json").write_text(json.dumps(payload, ensure_ascii=False, indent=1))
    (RESULTS / "panel_index_3.json").write_text(json.dumps(three, ensure_ascii=False, indent=1))
    for name, p in (("1-2к", payload), ("3к", three)):
        log.info("%s. Гедонический: %s; цепной: %s%%", name, p["hedonic_total"], p["chain_total_pct"])
        log.info("%s. Различимость: %s", name, p["detectability"])
    from src.index_figures import fig_panel_index, fig_panel_index_3
    fig_panel_index()
    fig_panel_index_3()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
