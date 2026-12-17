"""配对与状态的公开输入、输出。"""

from datetime import datetime
from typing import Annotated, Literal, Self
from uuid import UUID

from pydantic import AwareDatetime, BaseModel, Field, SecretStr, field_validator, model_validator

from ..auth.schemas import Confirm, Input

Platform = Literal["android", "ios"]
Role = Literal["monitor", "controller"]
Issue = Literal["permission_required", "capture_interrupted", "write_failed",
                "storage_full", "transfer_interrupted", "alert_failed"]
Sequence = Annotated[int, Field(strict=True, ge=1, le=9_007_199_254_740_991)]


class PairingRequest(Input):
    name: str = Field(min_length=1, max_length=64)
    platform: Platform
    role: Role

    @field_validator("name")
    @classmethod
    def valid_name(cls, value: str) -> str:
        name = value.strip()
        if not name or not name.isprintable():
            raise ValueError("设备名称不能为空或含控制字符")
        return name


class PairingOffer(PairingRequest):
    pairing_id: UUID
    proof: str = Field(repr=False, description="仅申请时返回，供同一手机会话确认")
    expires_at: datetime


class PairingConfirmation(Confirm):
    proof: SecretStr = Field(min_length=43, max_length=43)


class PairedDevice(PairingRequest):
    device_id: UUID
    paired_at: datetime


class PairingResult(PairedDevice):
    device_key: str = Field(repr=False, description="仅配对成功时交付本机一次")


class Snapshot(Input):
    capture: Literal["capturing", "stopped", "interrupted", "permission_required", "unknown"]
    writing: Literal["writing", "stopped", "failed", "storage_full", "unknown"]
    transmission: Literal["sending", "local_only", "interrupted", "unknown"]
    sound_alert: Literal["on", "off", "failed", "unknown"]
    last_reliable_write_at: AwareDatetime | None
    session: str | None = Field(default=None, min_length=1, max_length=96, pattern=r"^[a-zA-Z0-9_-]+$")
    lock_allowed: bool = False
    locked: bool = False
    protected: bool = False
    share_allowed: bool = False
    silence: bool = False
    input_at: AwareDatetime | None = None

    def issue(self) -> Issue | None:
        # 摘要优先提示影响存档的问题，详细快照仍保留各项状态。
        if self.writing == "storage_full":
            return "storage_full"
        if self.writing == "failed":
            return "write_failed"
        if self.capture == "permission_required":
            return "permission_required"
        if self.capture == "interrupted":
            return "capture_interrupted"
        if self.transmission == "interrupted":
            return "transfer_interrupted"
        if self.sound_alert == "failed":
            return "alert_failed"
        return None


class DeviceProof(Input):
    device_key: SecretStr = Field(min_length=43, max_length=43)


class Unbind(Confirm):
    device_key: SecretStr | None = Field(default=None, min_length=43, max_length=43)
    current_password: SecretStr | None = Field(default=None, max_length=128)


class RoleChange(DeviceProof, Confirm):
    role: Role
    role_version: int = Field(strict=True, ge=0)


class Binding(PairedDevice):
    role_version: int
    last_sequence: int


class DeviceReport(DeviceProof):
    role_version: int = Field(default=0, strict=True, ge=0)
    sequence: Sequence
    observed_at: AwareDatetime
    snapshot: Snapshot

    @model_validator(mode="after")
    def check_write_time(self) -> Self:
        if self.snapshot.input_at and self.snapshot.input_at > self.observed_at:
            raise ValueError("输入时间不能晚于报告时间")
        written = self.snapshot.last_reliable_write_at
        if written is not None and written > self.observed_at:
            raise ValueError("可靠写入时间不能晚于报告时间")
        if self.snapshot.writing == "writing" and written is None:
            raise ValueError("写入中需要提供可靠写入时间")
        return self


class ReportReceipt(BaseModel):
    sequence: Sequence
    received_at: datetime
    commands: list[dict] = Field(default_factory=list)


class DeviceSummary(PairedDevice):
    connection: Literal["unknown", "online", "lost"]
    last_connected_at: datetime | None
    last_report_at: datetime | None
    last_issue: Issue | None
    last_issue_at: datetime | None


class DevicePage(BaseModel):
    items: list[DeviceSummary]
    next: UUID | None


class DeviceStatus(DeviceSummary):
    source: Literal["device_report"] | None
    observed_at: datetime | None
    sequence: int | None
    last_snapshot: Snapshot | None
    current: Snapshot
    playback: Literal["unknown"] = "unknown"
    next_step: str
