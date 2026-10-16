import argparse
import getpass

from .config import Settings
from .store import Store


def main():
    parser = argparse.ArgumentParser(description="RoomGuard 本地管理")
    parser.add_argument("operation", choices=["init-db", "create-user"])
    parser.add_argument("--username")
    arguments = parser.parse_args()
    settings = Settings.from_env()
    store = Store(settings, initialize=arguments.operation == "init-db" or not settings.production)
    try:
        if arguments.operation == "init-db":
            print("数据库初始结构已创建。此命令不执行后续破坏性迁移。")
            return
        if not arguments.username:
            parser.error("create-user 需要 --username")
        password = getpass.getpass("账户密码，不会显示或记录 ")
        repeated = getpass.getpass("再次输入密码 ")
        if password != repeated:
            raise ValueError("两次密码不一致")
        store.create_account(arguments.username, password)
        print("账户已创建。")
    finally:
        store.engine.dispose()


if __name__ == "__main__":
    main()
