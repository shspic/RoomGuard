from dataclasses import dataclass
import os


@dataclass(frozen=True)
class Settings:
    database_url: str = "sqlite:///.data/roomguard.db"
    production: bool = False
    personal_https: bool = False
    trusted_origins: tuple[str, ...] = (
        "http://127.0.0.1:8000", "http://localhost:8000",
        "http://127.0.0.1:5173", "http://localhost:5173",
    )
    session_seconds: int = 86400
    pairing_seconds: int = 300
    confirmation_seconds: int = 120
    offline_seconds: int = 45
    command_seconds: int = 30

    def validate(self) -> None:
        if self.personal_https and any(not origin.startswith('https://') for origin in self.trusted_origins):
            raise ValueError('私网 HTTPS 模式需要明确配置 HTTPS 主控来源')
        if self.production:
            if not self.database_url.startswith("postgresql+psycopg://"):
                raise ValueError("生产模式需要 PostgreSQL，SQLite 只用于开发与测试")
            if not self.trusted_origins or any(
                not origin.startswith("https://") for origin in self.trusted_origins
            ):
                raise ValueError("生产模式必须明确配置 HTTPS 主控来源")
        if min(self.session_seconds, self.pairing_seconds,
               self.confirmation_seconds, self.offline_seconds,
               self.command_seconds) <= 0:
            raise ValueError("时限必须为正值")

    @classmethod
    def from_env(cls) -> "Settings":
        origins = os.environ.get("ROOMGUARD_TRUSTED_ORIGINS")
        settings = cls(
            database_url=os.environ.get("ROOMGUARD_DATABASE_URL", cls.database_url),
            production=os.environ.get("ROOMGUARD_PRODUCTION", "0") == "1",
            personal_https=os.environ.get("ROOMGUARD_PERSONAL_HTTPS", "0") == "1",
            trusted_origins=tuple(x.strip() for x in origins.split(",") if x.strip())
            if origins is not None else cls.trusted_origins,
        )
        settings.validate()
        return settings
