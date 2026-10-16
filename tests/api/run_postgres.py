"""在专属临时容器中验证 PostgreSQL，结束仅停止自己的容器。"""
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time
from uuid import uuid4

import psycopg

ROOT = Path(__file__).resolve().parents[2]
IMAGE = "postgres@sha256:2d2b8998d31037bf721cfdf764d76ba74171b4fab3431b7f72c27c56ddbdf9e3"


def command(*arguments):
    return subprocess.check_output(arguments, text=True).strip()


def main():
    name = "roomguard-step009-" + uuid4().hex[:12]
    password = secrets.token_urlsafe(32)
    evidence = ROOT / "DocuN" / "evidence" / "STEP-009"
    evidence.mkdir(parents=True, exist_ok=True)
    result = {"container": name, "image": IMAGE, "database": "synthetic_test_only"}
    started = False
    try:
        command("docker", "run", "--detach", "--name", name,
                "--label", "roomguard.purpose=STEP-009-test",
                "--publish", "127.0.0.1::5432",
                "--env", "POSTGRES_USER=roomguard_test",
                "--env", "POSTGRES_DB=roomguard_test",
                "--env", "POSTGRES_PASSWORD=" + password, IMAGE)
        started = True
        port = command("docker", "port", name, "5432/tcp").rsplit(":", 1)[1]
        for _ in range(60):
            try:
                with psycopg.connect(host="127.0.0.1", port=int(port), user="roomguard_test",
                                     password=password, dbname="roomguard_test", connect_timeout=2) as connection:
                    result["postgres_version"] = connection.execute("SELECT version()").fetchone()[0]
                break
            except psycopg.OperationalError:
                time.sleep(1)
        else:
            raise RuntimeError("测试 PostgreSQL 未在 60 秒内就绪")
        environment = os.environ.copy()
        environment["ROOMGUARD_TEST_DATABASE_URL"] = (
            f"postgresql+psycopg://roomguard_test:{password}@127.0.0.1:{port}/roomguard_test")
        environment["TEMP"] = environment["TMP"] = str(ROOT / ".cache" / "tmp")
        environment["PYTHONIOENCODING"] = "utf-8"
        completed = subprocess.run([sys.executable, "-m", "pytest", "tests/api", "-q",
            "-o", "faulthandler_timeout=30", "--basetemp=.cache/pytest-postgres-R001",
            "--junitxml=DocuN/evidence/STEP-009/pytest-postgres-R001.xml"],
            cwd=ROOT, env=environment, text=True, encoding="utf-8", capture_output=True, timeout=180)
        (evidence / "pytest-postgres-R001.log").write_text(
            completed.stdout + completed.stderr, encoding="utf-8")
        print(completed.stdout)
        result["test_exit_code"] = completed.returncode
        return completed.returncode
    finally:
        if started:
            result["stopped"] = command("docker", "stop", name) == name
        (evidence / "postgres-environment.json").write_text(
            json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        print(json.dumps({k: v for k, v in result.items() if k != "postgres_version"}))


if __name__ == "__main__":
    raise SystemExit(main())
