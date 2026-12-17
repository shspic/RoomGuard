"""仅由显式迁移命令创建数据库结构，服务启动只核对版本。"""

import hashlib
import os
from pathlib import Path

import psycopg
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

MIGRATIONS = Path(__file__).resolve().parents[1] / "migrations"


def database_url() -> str:
    url = os.environ.get("ROOMGUARD_DATABASE_URL")
    if not url:
        raise RuntimeError("请为 RoomGuard 设置独立的 ROOMGUARD_DATABASE_URL")
    return url


def make_pool(url: str) -> ConnectionPool:
    return ConnectionPool(
        url, min_size=1, max_size=6, open=False, timeout=5, max_waiting=32,
        kwargs={"row_factory": dict_row, "connect_timeout": 5,
                "options": "-c statement_timeout=8000 -c lock_timeout=4000"},
    )


def schema_files():
    for path in sorted(MIGRATIONS.glob("[0-9]*.sql")):
        sql = path.read_text(encoding="utf-8")
        yield path.name, hashlib.sha256(sql.encode()).hexdigest(), sql


def migrate(url: str) -> None:
    with psycopg.connect(url, connect_timeout=5) as db:
        db.execute("SELECT pg_advisory_xact_lock(hashtext('roomguard:migrations'))")
        db.execute("""CREATE TABLE IF NOT EXISTS roomguard_migrations (
                       filename text PRIMARY KEY, sha256 text NOT NULL,
                       applied_at timestamptz NOT NULL DEFAULT clock_timestamp())""")
        applied = dict(db.execute("SELECT filename, sha256 FROM roomguard_migrations"))
        for name, digest, sql in schema_files():
            if name in applied:
                if applied[name] != digest:
                    raise RuntimeError(f"已执行迁移的内容发生变化，停止执行 {name}")
                continue
            db.execute(sql)
            db.execute("INSERT INTO roomguard_migrations(filename, sha256) VALUES (%s, %s)",
                       (name, digest))


def check_schema(db: psycopg.Connection) -> None:
    expected = {name: digest for name, digest, _ in schema_files()}
    actual = {row["filename"]: row["sha256"]
              for row in db.execute("SELECT filename, sha256 FROM roomguard_migrations")}
    if not expected or actual != expected:
        raise RuntimeError("数据库迁移记录与当前版本不一致，拒绝启动")


if __name__ == "__main__":
    try:
        migrate(database_url())
    except psycopg.Error:
        raise SystemExit("迁移失败。请核对独立数据库、连接权限和当前结构。") from None
    print("RoomGuard 数据库迁移已完成")
