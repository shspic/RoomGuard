"""所有片段时间均为 Unix 毫秒。授权只针对本次列明的资料和两个独立用途。"""

from typing import Annotated, Literal, Self
from uuid import UUID

from pydantic import Field, SecretStr, StrictBool, field_validator, model_validator

from ..auth.schemas import Input
from ..devices.schemas import DeviceProof

Provider = Literal["deepseek", "openai", "claude", "gemini", "glm", "kimi", "minimax"]
ModelId = Annotated[str, Field(pattern=r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,119}$")]
Millis = Annotated[int, Field(strict=True, ge=1, le=4102444800000)]
Digest = Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]


class Key(Input):
    secret: SecretStr = Field(min_length=10, max_length=1024)
    version: UUID | None = None

    @field_validator("secret")
    @classmethod
    def token(cls, secret):
        if any(ord(x) < 33 or ord(x) > 126 for x in secret.get_secret_value()):
            raise ValueError("请检查凭据")
        return secret


class Version(Input):
    version: UUID


class Remove(Version):
    current_password: SecretStr = Field(min_length=1, max_length=128)


class Item(Input):
    clip_id: UUID
    start_ms: Millis
    samples: int = Field(strict=True, gt=0, le=4_800_000)
    sha256: Digest

    @property
    def end_ms(self):
        return self.start_ms + (self.samples + 15) // 16


class Phone(Item, DeviceProof):
    granted: StrictBool


class Range(Input):
    source: UUID
    start_ms: Millis
    end_ms: Millis

    @model_validator(mode="after")
    def valid(self) -> Self:
        if not 0 < self.end_ms - self.start_ms <= 86_400_000:
            raise ValueError("每次请选择 24 小时以内")
        return self


class Generation(Input):
    writer: Provider | Literal["local", "ollama"]
    writer_model: ModelId
    writer_key: UUID | None = None
    text_granted: StrictBool
    expires_minutes: int = Field(strict=True, ge=1, le=1440)


class Plan(Range, Generation):
    kind: Literal["self", "remote"]
    speech: Literal["local", "openai"]
    speech_model: ModelId
    speech_key: UUID | None = None
    windows_granted: StrictBool
    cloud_audio_granted: StrictBool
    period_minutes: int = Field(strict=True, ge=1, le=1440)
    watch: list[Annotated[str, Field(min_length=1, max_length=60)]] = Field(max_length=25)
    notify: StrictBool
    items: list[Item] = Field(min_length=1, max_length=300)

    @model_validator(mode="after")
    def ordered(self) -> Self:
        if len({item.clip_id for item in self.items}) != len(self.items):
            raise ValueError("片段不能重复")
        if any(not w.strip() or not w.isprintable() for w in self.watch):
            raise ValueError("请检查关注内容")
        cursor = self.start_ms
        for item in self.items:
            if item.start_ms < cursor or item.end_ms > self.end_ms:
                raise ValueError("片段重叠或超出所选范围")
            cursor = item.end_ms
        return self


class Diagnosis(Range, Generation):
    digest: Digest


class Action(Input):
    action: Literal["pause", "resume", "revoke_audio", "revoke_text", "summarize"]


class Erase(Input):
    current_password: SecretStr = Field(min_length=1, max_length=128)
