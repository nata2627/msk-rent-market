"""Разовая сверка прохода «с животными» по округу против его районов.

    python -m etl.pets_okrug_check --okrug СЗАО --rooms 1

Зачем. Ежедневный проход с фильтром «можно с животными» по 146 районам
делает около 317 запросов, а по 12 округам сделал бы около 161. Прежде чем
переводить боевой сбор на округа, нужно убедиться на одном округе (~10
запросов), что параметр district[0]=<okrug_id>&pets=1 на площадке не теряет
районы и поселения по сравнению с уже собранным дневным срезом в базе.

В базу ничего не пишется: читаются только сегодняшние наблюдения округа.
"""
from __future__ import annotations

import argparse
import json
import logging
import math
from collections import Counter
from datetime import date

from etl import config, db
from etl.browser_client import BrowserClient
from etl.cian_client import CianClient
from etl.districts import CACHE, build, collect_nodes, okrugs_from_districts
from etl.partition import Bucket

log = logging.getLogger("pets_okrug_check")

SQL_OKRUG_OFFERS = """
select ob.offer_id,
       coalesce(ob.pets_platform_allowed, false) as pets_allowed,
       o.district
from core.offer_observation ob
join core.offer o using (source, offer_id)
where ob.source = 'cian'
  and ob.snapshot_date = %s
  and o.okrug = %s
  and o.rooms_count = %s
"""


def resolve_okrug(conn, name: str) -> tuple[int, str, list[str]]:
    """Найти (okrug_id, name, districts) по кешу районов или узлам raw."""
    okrugs: list[dict] = []
    if CACHE.exists():
        okrugs = okrugs_from_districts(json.loads(CACHE.read_text(encoding="utf-8")))
    if not okrugs:
        districts, _ = build(collect_nodes(conn))
        okrugs = okrugs_from_districts(districts)
    for item in okrugs:
        if item["name"] == name:
            return item["id"], item["name"], item["districts"]
    known = ", ".join(o["name"] for o in okrugs)
    raise ValueError(f"Округ «{name}» не найден. Доступны: {known}")


def load_db_okrug(conn, snapshot_date: date, okrug: str,
                  room_code: str) -> tuple[set[str], set[str], dict[str, str]]:
    """Все объявления округа за дату и подмножество с pets_platform_allowed."""
    all_ids: set[str] = set()
    allowed_ids: set[str] = set()
    by_district: dict[str, str] = {}
    with conn.cursor() as cur:
        cur.execute(SQL_OKRUG_OFFERS, (snapshot_date, okrug, int(room_code)))
        for offer_id, allowed, district in cur.fetchall():
            oid = str(offer_id)
            all_ids.add(oid)
            if allowed:
                allowed_ids.add(oid)
            by_district[oid] = district or "без района"
    return all_ids, allowed_ids, by_district


def fetch_okrug_pets(client, bucket: Bucket) -> tuple[set[str], int, int]:
    """Обойти один округ с фильтром «можно с животными» без записи в базу."""
    offers, claimed = client.search(bucket, page=1, pets_only=True)
    ids = {str(o["id"]) for o in offers if o.get("id") is not None}
    if claimed == 0:
        return ids, 0, 1
    pages = min(math.ceil(claimed / config.PAGE_SIZE), config.MAX_PAGE)
    for page in range(2, pages + 1):
        page_offers, _ = client.search(bucket, page=page, pets_only=True)
        if not page_offers:
            break
        ids.update(str(o["id"]) for o in page_offers if o.get("id") is not None)
    return ids, claimed, pages


def compare(okrug_ids: set[str], db_allowed: set[str], db_all: set[str],
            by_district: dict[str, str]) -> dict:
    """Сравнить выдачу округа с тем, что собрано по его районам в базе."""
    both = okrug_ids & db_allowed
    missed = db_allowed - okrug_ids
    extra_seen = (okrug_ids - db_allowed) & db_all
    extra_fresh = okrug_ids - db_all
    missed_by_district = dict(
        Counter(by_district.get(oid, "без района") for oid in missed).most_common()
    )
    recall = round(100.0 * len(both) / len(db_allowed), 2) if db_allowed else None
    return {
        "okrug_count": len(okrug_ids),
        "db_allowed_count": len(db_allowed),
        "db_all_count": len(db_all),
        "both_count": len(both),
        "recall_pct": recall,
        "missed_in_okrug": len(missed),
        "missed_by_district": missed_by_district,
        "extra_in_db_not_allowed": len(extra_seen),
        "extra_new_after_crawl": len(extra_fresh),
    }


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s",
                        datefmt="%H:%M:%S")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--okrug", required=True, help="название округа, например СЗАО")
    parser.add_argument("--rooms", default="1", help="комнатности через запятую (по умолчанию 1)")
    parser.add_argument("--date", default=date.today().isoformat(), help="дата снимка YYYY-MM-DD")
    parser.add_argument("--transport", default="browser", choices=("browser", "html", "api"))
    parser.add_argument("--json", action="store_true", help="вывести итог в JSON")
    args = parser.parse_args()

    snap = date.fromisoformat(args.date)
    rooms = [r.strip() for r in args.rooms.split(",") if r.strip()]

    client = BrowserClient() if args.transport == "browser" else CianClient(transport=args.transport)
    report: dict = {"okrug": args.okrug, "date": snap.isoformat(), "rooms": {}}
    try:
        with db.connect() as conn:
            okrug_id, okrug_name, districts = resolve_okrug(conn, args.okrug)
            report["okrug_id"] = okrug_id
            report["districts_in_ref"] = len(districts)
            for code in rooms:
                db_all, db_allowed, by_dist = load_db_okrug(conn, snap, okrug_name, code)
                bucket = Bucket(district_id=okrug_id, okrug=okrug_name, rooms=code)
                okrug_ids, claimed, pages = fetch_okrug_pets(client, bucket)
                stats = compare(okrug_ids, db_allowed, db_all, by_dist)
                stats.update(claimed=claimed, pages=pages, truncated=claimed > config.BUCKET_CAPACITY)
                report["rooms"][code] = stats
                log.info(
                    "Округ %s (id=%d), комнат=%s: заявлено %d (%d стр.), "
                    "собрано %d, в базе allowed %d, совпало %d (покрытие %s%%), "
                    "потеряно %d, лишних в базе %d, новых %d",
                    okrug_name, okrug_id, code, claimed, pages,
                    stats["okrug_count"], stats["db_allowed_count"], stats["both_count"],
                    stats["recall_pct"], stats["missed_in_okrug"],
                    stats["extra_in_db_not_allowed"], stats["extra_new_after_crawl"],
                )
                if stats["missed_by_district"]:
                    top = ", ".join(f"{k}: {v}" for k, v in list(stats["missed_by_district"].items())[:8])
                    log.info("  потери по районам: %s", top)
    finally:
        if hasattr(client, "close"):
            client.close()

    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
