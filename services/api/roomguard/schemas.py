from typing import Literal
from uuid import UUID
from pydantic import BaseModel, ConfigDict, Field


class StrictModel(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False)


class Login(StrictModel):
    username: str = Field(min_length=1, max_length=80)
    password: str = Field(min_length=1, max_length=256)
    client: Literal["browser", "mobile"] = "browser"


class PairDevice(StrictModel):
    code: str = Field(min_length=32, max_length=64)
    name: str = Field(min_length=1, max_length=80)
    platform: Literal["android", "ios"]
    locally_confirmed: Literal[True]


class DeviceReport(StrictModel):
    boot_id: UUID
    capture_session_id: UUID | None = None
    report_seq: int = Field(ge=0, le=2147483647)
    capture: Literal["CAPTURING", "STOPPED", "INTERRUPTED", "PERMISSION_REQUIRED", "UNKNOWN"]
    storage: Literal["WRITING", "READY", "ERROR", "DISABLED", "UNKNOWN"]
    media: Literal["IDLE", "STREAMING", "RECONNECTING", "UNKNOWN"]
    microphone: Literal["GRANTED", "DENIED", "UNKNOWN"]
    network: Literal["ONLINE", "OFFLINE", "UNKNOWN"]
    frame_age_ms: int | None = Field(default=None, ge=0, le=86400000)
    write_age_ms: int | None = Field(default=None, ge=0, le=86400000)
    observed_at: float = Field(gt=0)
    error: str | None = Field(default=None, max_length=240)


class DeviceHello(StrictModel):
    type: Literal["hello"]
    report: DeviceReport


class ReportMessage(StrictModel):
    type: Literal["report"]
    report: DeviceReport


Action = Literal["QUERY_STATUS", "QUERY_ARCHIVE", "RECOVER_CAPTURE", "STOP_MONITORING"]


class NewCommand(StrictModel):
    action: Action
    idempotency_key: str = Field(min_length=8, max_length=100)
    capture_session_id: UUID | None = None
    confirmation: str | None = Field(default=None, max_length=64)
    confirmed: bool = False


class ConfirmAction(StrictModel):
    action: Literal["STOP_MONITORING", "UNBIND_DEVICE"]
    device_id: UUID
    password: str = Field(min_length=1, max_length=256)


class Unbind(StrictModel):
    confirmation: str = Field(min_length=32, max_length=64)
    confirmed: Literal[True]


class CommandAck(StrictModel):
    type: Literal["ack"]
    command_id: UUID
    status: Literal["RECEIVED", "EXECUTING", "SUCCEEDED", "FAILED"]
    failure_reason: str | None = Field(default=None, max_length=240)
    report: DeviceReport | None = None


class SoundEvent(StrictModel):
    event_id: UUID
    capture_session_id: UUID
    occurred_at: float = Field(gt=0)
    kind: Literal["SUDDEN_LOUD", "IMPACT", "SUSPECTED_GLASS_BREAK", "CONTINUOUS_NOISE"]
    confidence: float = Field(ge=0, le=1)
    model_version: str = Field(min_length=1, max_length=80)


class FalsePositive(StrictModel):
    false_positive: bool
