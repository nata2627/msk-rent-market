"""Окно ночной копии в scripts/box_backup.sh.

После многодневного простоя (например 05-06.12.2026) окно в три дня
пропускало бы последний собранный до простоя день, поэтому ночная копия
тянет начало окна до даты прошлой успешной копии, но не глубже 14 дней.

docker, rclone, age и утилиты подменяются заглушками во временном
каталоге — сеть и живая база не трогаются."""
import os
import shutil
import subprocess
from datetime import date, timedelta
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def run_backup(tmp_path, last_daily: str | None):
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    state = repo / "data" / "backup_state"
    state.mkdir(parents=True)
    shutil.copy(ROOT / "scripts" / "box_backup.sh", repo / "scripts")
    (repo / "scripts" / "box_notify.sh").write_text("#!/bin/bash\nexit 0\n")
    (repo / "scripts" / "db_check.sh").write_text("#!/bin/bash\nexit 0\n")
    (repo / "scripts" / "db_check.sh").chmod(0o755)
    (repo / ".env").write_text("BACKUP_AGE_RECIPIENT=age1test\n")

    today = date.today()
    iso_year, iso_week, _ = today.isocalendar()
    (state / "full").write_text(f"{iso_year}-W{iso_week:02d}\n")
    if last_daily is not None:
        (state / "daily").write_text(last_daily + "\n")

    bindir = tmp_path / "bin"
    bindir.mkdir()
    sql_log = tmp_path / "sql.log"

    (bindir / "docker").write_text(f"""#!/bin/bash
printf '%s\\n' "$*" >> {sql_log}
exit 0
""")
    (bindir / "rclone").write_text("""#!/bin/bash
case "$*" in
  *" md5sum "*) echo "deadbeef  part" ;;
  *" size "*)   echo '{"bytes":10}' ;;
  *" rcat "*)   cat >/dev/null ;;
esac
exit 0
""")
    (bindir / "age").write_text("#!/bin/bash\ncat\n")
    (bindir / "timeout").write_text('#!/bin/bash\nshift\nexec "$@"\n')
    (bindir / "md5sum").write_text("#!/bin/bash\ncat >/dev/null\necho 'deadbeef  -'\n")
    (bindir / "sleep").write_text("#!/bin/bash\nexit 0\n")
    for p in bindir.iterdir():
        p.chmod(0o755)

    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}")
    r = subprocess.run(["bash", str(repo / "scripts" / "box_backup.sh")],
                       env=env, capture_output=True, text=True, timeout=30)
    return r, sql_log.read_text(), (state / "daily").read_text().strip(), today.isoformat()


def test_окно_тянется_до_последней_копии_после_простоя(tmp_path):
    four_days_ago = (date.today() - timedelta(days=4)).isoformat()
    r, sql, new_daily, today = run_backup(tmp_path, four_days_ago)
    assert r.returncode == 0
    assert new_daily == today
    assert (f"least(date '{today}' - 2, greatest(date '{four_days_ago}', "
            f"date '{today}' - 14))") in sql


def test_без_отметки_берется_окно_в_три_дня(tmp_path):
    r, sql, new_daily, today = run_backup(tmp_path, None)
    assert r.returncode == 0
    assert new_daily == today
    assert f"snapshot_date >= date '{today}' - 2)" in sql
    assert "least(" not in sql


def test_битая_отметка_не_попадает_в_sql(tmp_path):
    r, sql, _, today = run_backup(tmp_path, "not-a-date; drop table raw.bucket")
    assert r.returncode == 0
    assert f"snapshot_date >= date '{today}' - 2)" in sql
    assert "drop table" not in sql
