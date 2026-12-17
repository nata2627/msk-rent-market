"""Тесты сверки прохода «с животными» по округу (на фикстурах, без сети)."""
import json

import pytest

from etl import districts as dist_mod
from etl import pets_okrug_check as chk
from etl.partition import Bucket


class _FakeClient:
    def __init__(self, pages):
        self.pages = pages
        self.calls = []

    def search(self, bucket, page=1, pets_only=False):
        self.calls.append((bucket.district_id, bucket.rooms, page, pets_only))
        return self.pages[page - 1]


def test_fetch_okrug_pets_paginates_with_pets_filter():
    client = _FakeClient([
        ([{"id": 1}, {"id": 2}], 60),
        ([{"id": 3}, {"id": 4}], 60),
        ([{"id": 5}], 60),
    ])
    bucket = Bucket(district_id=8, okrug="ЮВАО", rooms="1")
    ids, claimed, pages = chk.fetch_okrug_pets(client, bucket)
    assert ids == {"1", "2", "3", "4", "5"}
    assert claimed == 60
    assert pages == 3
    assert client.calls == [(8, "1", 1, True), (8, "1", 2, True), (8, "1", 3, True)]


def test_fetch_okrug_pets_stops_on_empty_page():
    client = _FakeClient([
        ([{"id": 10}], 100),
        ([], 100),
    ])
    ids, claimed, pages = chk.fetch_okrug_pets(client, Bucket(district_id=8, rooms="2"))
    assert ids == {"10"}
    assert claimed == 100
    assert pages == 4
    assert len(client.calls) == 2


def test_compare_splits_missed_extra_and_fresh():
    okrug_ids = {"1", "2", "4", "5"}
    db_allowed = {"1", "2", "3"}
    db_all = {"1", "2", "3", "4"}
    by_district = {"1": "Марьино", "2": "Марьино", "3": "Люблино", "4": "Кузьминки"}
    res = chk.compare(okrug_ids, db_allowed, db_all, by_district)
    assert res == {
        "okrug_count": 4,
        "db_allowed_count": 3,
        "db_all_count": 4,
        "both_count": 2,
        "recall_pct": 66.67,
        "missed_in_okrug": 1,
        "missed_by_district": {"Люблино": 1},
        "extra_in_db_not_allowed": 1,
        "extra_new_after_crawl": 1,
    }


def test_resolve_okrug_reads_cache_and_rejects_unknown(tmp_path, monkeypatch):
    cache = tmp_path / "moscow_districts.json"
    cache.write_text(json.dumps([
        {"id": 77, "name": "Марьино", "okrug": "ЮВАО", "okrug_id": 8, "type": "raion"},
        {"id": 78, "name": "Люблино", "okrug": "ЮВАО", "okrug_id": 8, "type": "raion"},
    ], ensure_ascii=False), encoding="utf-8")
    monkeypatch.setattr(chk, "CACHE", cache)
    monkeypatch.setattr(dist_mod, "CACHE", cache)

    oid, name, dists = chk.resolve_okrug(None, "ЮВАО")
    assert (oid, name, dists) == (8, "ЮВАО", ["Люблино", "Марьино"])

    with pytest.raises(ValueError, match="ЮВАО"):
        chk.resolve_okrug(None, "Несуществующий")
