"""Узкий срез не повторяет то, что ночной полный обход уже собрал.

docker подменяется заглушкой: на вопрос о покрытии она отвечает числом
покрытых комнатностей, а запуск контейнера сбора записывает в журнал.
Скрипт копируется во временный каталог, чтобы журналы и замок прогона не
ложились в настоящий data/."""
import os
import shutil
import subprocess
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def run_daily(tmp_path, covered: str, mode="narrow", extra_env=None, before_run=None):
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    shutil.copy(ROOT / "scripts" / "box_daily.sh", repo / "scripts")
    shutil.copy(ROOT / "scripts" / "psi.sh", repo / "scripts")
    (repo / "scripts" / "box_notify.sh").write_text(f'#!/bin/bash\necho "$1|$2" >> "{tmp_path / "sent"}"\nexit 0\n')
    (repo / "scripts" / "box_marts.sh").write_text("#!/bin/bash\necho 'Done.'\n")
    (repo / "scripts" / "box_marts.sh").chmod(0o755)
    (repo / "scripts" / "box_numbers.sh").write_text("#!/bin/bash\nexit 0\n")
    (repo / "scripts" / "box_numbers.sh").chmod(0o755)
    bindir = tmp_path / "bin"
    bindir.mkdir()
    calls = tmp_path / "calls"
    (bindir / "docker").write_text(f"""#!/bin/bash
echo "$*" >> {calls}
case "$*" in
  *pg_isready*) exit 0 ;;
  *"count(distinct b.rooms)"*) echo {covered} ;;
esac
exit 0
""")
    (bindir / "docker").chmod(0o755)
    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}")
    if extra_env:
        env.update(extra_env)
    if before_run:
        before_run(repo)
    r = subprocess.run(["bash", str(repo / "scripts" / "box_daily.sh"), mode, "2026-10-23"],
                       env=env, capture_output=True, text=True, timeout=60)
    log = next((repo / "data" / "logs").glob("box_*.log")).read_text()
    return r, log, calls.read_text() if calls.exists() else ""


def test_narrow_skipped_when_day_covered(tmp_path):
    r, log, calls = run_daily(tmp_path, "2")
    assert r.returncode == 0
    assert "уже покрыты" in log
    assert "rent-collector" not in calls


def test_narrow_runs_when_one_room_missing(tmp_path):
    _, log, calls = run_daily(tmp_path, "1")
    assert "уже покрыты" not in log
    assert "rent-collector" in calls


def test_full_is_never_skipped(tmp_path):
    _, log, calls = run_daily(tmp_path, "9", mode="full")
    assert "уже покрыты" not in log
    assert "rent-collector" in calls


def test_price_estimates_follow_every_collection(tmp_path):
    # Модель недельная, а оценки выдачи пересчитываются после каждого
    # сбора: иначе вышедшее после воскресенья ждало бы оценки неделю.
    _, log, calls = run_daily(tmp_path, "1")
    assert "rent-price:latest python -m src.price_model --serve" in calls
    assert "=== Оценки цены" in log


def test_waits_for_short_lock_and_runs(tmp_path):
    # Короткая служебная задача (витрина, ночная копия) освобождает замок
    # за секунды — срез дожидается, а не бросает день молча (07.12.2026).
    def hold_briefly(repo):
        lock = repo / "data" / "box.lock"
        lock.mkdir(parents=True)
        threading.Timer(0.3, lock.rmdir).start()

    r, log, calls = run_daily(
        tmp_path, "1",
        extra_env={"LOCK_WAIT_SEC": "3", "LOCK_WAIT_STEP": "1"},
        before_run=hold_briefly,
    )
    assert r.returncode == 0
    assert "Предыдущий прогон ещё идёт" not in log
    assert "rent-collector" in calls


def test_exits_when_lock_stays_busy(tmp_path):
    def hold_forever(repo):
        (repo / "data" / "box.lock").mkdir(parents=True)

    r, log, calls = run_daily(
        tmp_path, "1",
        extra_env={"LOCK_WAIT_SEC": "1", "LOCK_WAIT_STEP": "1"},
        before_run=hold_forever,
    )
    assert r.returncode == 0
    assert "Предыдущий прогон ещё идёт" in log
    assert "rent-collector" not in calls
    assert (tmp_path / "repo" / "data" / "retry" / "narrow").read_text().strip() == "2026-10-23"
    assert "lock-busy-narrow|Прогон не смог стартовать: замок занят" in (tmp_path / "sent").read_text()


def test_sigterm_kills_container_and_releases_lock(tmp_path):
    # При таймауте systemd (SIGTERM) скрипт обязан остановить контейнер и
    # снять data/box.lock, иначе замок повиснет до конца суток (13.12.2026).
    import signal

    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    shutil.copy(ROOT / "scripts" / "box_daily.sh", repo / "scripts")
    shutil.copy(ROOT / "scripts" / "psi.sh", repo / "scripts")
    (repo / "scripts" / "box_notify.sh").write_text("#!/bin/bash\nexit 0\n")
    bindir = tmp_path / "bin"
    bindir.mkdir()
    calls = tmp_path / "calls"
    started = tmp_path / "started"
    (bindir / "docker").write_text(f"""#!/bin/bash
echo "$*" >> "{calls}"
case "$*" in
  *pg_isready*) exit 0 ;;
  *"count(distinct b.rooms)"*) echo 0 ;;
  *"run --rm"*)
    touch "{started}"
    exec sleep 30 ;;
esac
exit 0
""")
    (bindir / "docker").chmod(0o755)
    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}")

    proc = subprocess.Popen(
        ["bash", str(repo / "scripts" / "box_daily.sh"), "narrow", "2026-12-13"],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    deadline = time.time() + 10
    while not started.exists() and time.time() < deadline:
        time.sleep(0.05)
    assert started.exists(), "docker run не успел стартовать"
    assert (repo / "data" / "box.lock").is_dir()

    proc.send_signal(signal.SIGTERM)
    proc.wait(timeout=10)
    assert not (repo / "data" / "box.lock").exists()
    assert "kill rent_collect" in calls.read_text()


def test_only_daily_timer_is_persistent():
    # Persistent=true только у rent-daily.timer: при включении после простоя
    # остальные таймеры иначе стартуют в ту же секунду и перехватывают замок.
    timers = sorted((ROOT / "deploy" / "systemd").glob("rent-*.timer"))
    assert timers
    persistent = [t.name for t in timers if "Persistent=true" in t.read_text()]
    assert persistent == ["rent-daily.timer"]
