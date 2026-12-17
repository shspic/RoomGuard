"""账号请求中的地址、验证码、浏览器与移动端凭据约定。"""

import re
from datetime import datetime
from typing import Annotated, Literal, Self
from uuid import UUID

from email_validator import EmailNotValidError, validate_email
from pydantic import BaseModel, ConfigDict, Field, SecretStr, model_validator

Channel = Literal["phone", "email"]
Purpose = Literal["register", "login", "reset"]
Client = Literal["web", "mobile"]
Password = Annotated[SecretStr, Field(min_length=15, max_length=128)]
Code = Annotated[str, Field(pattern=r"^[0-9]{6}$")]


class Input(BaseModel):
    model_config = ConfigDict(extra="forbid")


class Target(Input):
    channel: Channel
    address: str = Field(min_length=1, max_length=254, repr=False)

    @model_validator(mode="after")
    def normalize_address(self) -> Self:
        address = self.address.strip()
        if self.channel == "phone":
            if re.fullmatch(r"1[3-9][0-9]{9}", address):
                address = "+86" + address
            if not re.fullmatch(r"\+[1-9][0-9]{7,14}", address):
                raise ValueError("手机号格式不正确")
        else:
            try:
                verified = validate_email(address, check_deliverability=False, allow_smtputf8=False)
            except EmailNotValidError:
                raise ValueError("邮箱格式不正确") from None
            address = verified.ascii_email.lower()
        self.address = address
        return self


class Challenge(Target):
    purpose: Purpose


class Proof(Target):
    challenge_id: UUID
    code: Code = Field(repr=False)


class Register(Proof):
    password: Password
    invitation: str | None = Field(default=None, max_length=100, repr=False)


class Login(Target):
    device_id: UUID
    client: Client
    password: SecretStr | None = Field(default=None, min_length=1, max_length=128)
    challenge_id: UUID | None = None
    code: Code | None = Field(default=None, repr=False)

    @model_validator(mode="after")
    def one_method(self) -> Self:
        if self.password is None:
            if self.code is None or self.challenge_id is None:
                raise ValueError("请提供登录验证码及对应请求")
        elif self.code is not None or self.challenge_id is not None:
            raise ValueError("一次只能使用一种登录方式")
        return self


class Reset(Proof):
    new_password: Password


class Change(Input):
    current_password: SecretStr = Field(min_length=1, max_length=128)
    new_password: Password


class LocalVerification(Input):
    current_password: SecretStr = Field(min_length=1, max_length=128)


class LocalDelete(LocalVerification):
    clip_id: UUID


class Confirm(Input):
    confirm: bool = Field(strict=True)

    @model_validator(mode="after")
    def confirmed(self) -> Self:
        if not self.confirm:
            raise ValueError("需要明确确认")
        return self


class AccountStatus(Input):
    enabled: bool = Field(strict=True)


class ChallengeAccepted(BaseModel):
    challenge_id: UUID
    expires_at: datetime


class AccountRef(BaseModel):
    account_id: UUID


class SessionIssued(AccountRef):
    expires_at: datetime
    access_token: str | None = Field(default=None, repr=False, description="仅移动端返回")


class AccountState(AccountRef):
    enabled: bool


class AccountView(AccountState):
    channel: Channel
    address: str = Field(description="脱敏后的手机号或邮箱")
    is_admin: bool


class AccountPage(BaseModel):
    items: list[AccountView]
    next: UUID | None


class SecurityEvent(BaseModel):
    kind: str
    happened_at: datetime


class InvitationCreated(BaseModel):
    id: UUID
    expires_at: datetime
    code: str = Field(repr=False, description="仅创建时返回一次")


class InvitationInfo(BaseModel):
    id: UUID
    created_at: datetime
    expires_at: datetime
    used_at: datetime | None
    revoked_at: datetime | None


class InvitationPage(BaseModel):
    items: list[InvitationInfo]
    next: UUID | None


class ErrorBody(BaseModel):
    code: str
    message: str
    request_id: str
