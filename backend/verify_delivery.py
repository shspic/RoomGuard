"""在服务电脑配置 RoomGuard，向本人收件地址各发一次测试码并在本窗口核对。"""

import hashlib
import hmac
import os
from pathlib import Path
import re
import secrets
import smtplib
import sys
import tkinter as tk
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from time import monotonic
from tkinter import messagebox, ttk
from uuid import uuid4

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))

from app.auth.delivery import Pending
from app.auth.schemas import Target
from app.auth.security import DeliveryUnavailable, Settings
from app.configure_delivery import LABELS, load_delivery, save, validate


def record(channel, event):
    # 仅记录固定枚举和时间。用独立文件区分多次手动运行。
    if channel not in ("window", "phone", "email") or event not in {
        "ready", "closed", "saved", "configured", "requested", "accepted", "verified",
        "expired", "exhausted", "uncertain", "refused", "unavailable", "smtp_auth_failed",
        "network_error", "smtp_format_error", "smtp_connection_failed",
    }:
        raise ValueError()
    if TRACE:
        with TRACE.open("a", encoding="ascii") as output:
            output.write(f"{datetime.now().astimezone().isoformat(timespec='seconds')} {channel} {event}\n")


def deliver(origin, channel, address, reference, salt):
    try:
        sender = load_delivery(origin)
        code = sender.send(channel, address, "register", reference)
        return "accepted", hmac.digest(salt, code.encode("ascii"), hashlib.sha256)
    except Pending:
        return "uncertain", None
    except smtplib.SMTPAuthenticationError:
        return "smtp_auth_failed", None
    except smtplib.SMTPException:
        return "smtp_connection_failed", None
    except UnicodeError:
        return "smtp_format_error", None
    except DeliveryUnavailable:
        return "refused", None
    except OSError:
        return "network_error", None
    except Exception:
        return "unavailable", None


class Channel:
    def __init__(self, tabs, channel):
        self.channel = channel
        self.pending = self.digest = None
        self.attempted = False
        panel = ttk.Frame(tabs, padding=(20, 16))
        tabs.add(panel, text="   " + LABELS[channel] + "   ")
        panel.columnconfigure(1, weight=1)
        phone = channel == "phone"

        def entry(row, label, hidden=True):
            ttk.Label(panel, text=label).grid(row=row, column=0, sticky="w", padx=(0, 14), pady=7)
            box = ttk.Entry(panel, show="●" if hidden else "", exportselection=False, width=36)
            box.grid(row=row, column=1, sticky="ew", ipady=4)
            return box

        self.name = entry(0, "AccessKey ID" if phone else "Gmail 发件邮箱")
        self.secret = entry(1, "AccessKey Secret" if phone else "Google 应用专用密码")
        self.save_button = ttk.Button(panel, text="加密保存此通道", command=self.configure)
        self.save_button.grid(row=2, column=1, sticky="w", pady=6)
        ttk.Separator(panel).grid(row=3, columnspan=2, sticky="ew", pady=10)
        self.address = entry(4, "本人大陆手机号" if phone else "本人收件邮箱", False)
        self.send_button = ttk.Button(panel, text="发送 1 条测试短信（可能收费）" if phone else
                                      "发送 1 封测试邮件", command=self.send)
        self.send_button.grid(row=5, column=1, sticky="w", pady=5)
        self.code = entry(6, "收到的 6 位测试码")
        self.confirm = ttk.Button(panel, text="核对实际送达", state="disabled", command=self.verify)
        self.confirm.grid(row=7, column=1, sticky="w", pady=6)
        self.note = ttk.Label(panel, foreground="#09665b", wraplength=530)
        self.note.grid(row=8, columnspan=2, sticky="w", pady=(9, 0))
        self.note.configure(text="请填上方两项并保存。保存后再输入本人收件地址。")
        self.code.bind("<Return>", lambda e: self.verify())
        self.saved = ttk.Label(panel, text="已加密保存，可直接验证", foreground="#087568")
        self.change = ttk.Button(panel, text="更换凭据", command=self.edit)
        self.refresh()

    def refresh(self):
        if self.attempted:
            return
        try:
            ready = load_delivery(get_origin()).status[self.channel] == "configured"
        except ValueError:
            ready = False
        if ready and not self.name.get() and not self.secret.get():
            for box in (self.name, self.secret, self.save_button):
                box.grid_remove()
            for label in self.saved.master.grid_slaves(column=0):
                if int(label.grid_info()["row"]) in (0, 1):
                    label.configure(text="")
            self.saved.grid(row=0, column=0, columnspan=2, sticky="w")
            self.change.grid(row=0, column=1, sticky="e")
            self.note.configure(text="配置已成功回读。请填本人收件地址，确认发送并核对收到的测试码。")
            record(self.channel, "configured")
        else:
            self.edit()

    def edit(self):
        self.saved.grid_remove()
        self.change.grid_remove()
        phone = self.channel == "phone"
        for label in self.saved.master.grid_slaves(column=0):
            row = int(label.grid_info()["row"])
            if row in (0, 1):
                label.configure(text=(("AccessKey ID", "AccessKey Secret") if phone else
                                      ("Gmail 发件邮箱", "Google 应用专用密码"))[row])
        for box in (self.name, self.secret, self.save_button):
            box.grid()
        self.note.configure(text="请填上方两项并保存。保存后再输入本人收件地址。")

    def configure(self):
        try:
            scope = get_origin()
            pair = validate(self.channel, self.name.get(), self.secret.get())
        except ValueError:
            self.note.configure(text="请核对 HTTPS 地址、两项凭据及输入格式。应用专用密码为 16 位。")
            return
        try:
            if load_delivery(scope).status[self.channel] != "unconfigured":
                if not messagebox.askyesno("RoomGuard", "确定替换此地址下当前通道的已有配置？"):
                    return
            save(scope, self.channel, pair)
            if load_delivery(scope).status[self.channel] != "configured":
                raise ValueError()
        except Exception:
            self.note.configure(text="未能保存并回读，请检查本机 Windows 用户和配置目录。")
            return
        self.name.delete(0, "end")
        self.secret.delete(0, "end")
        origin.configure(state="readonly")
        self.refresh()
        self.note.configure(text="已在本机加密保存。尚未发送，请核对下方收件地址。")
        self.address.focus_set()
        record(self.channel, "saved")

    def send(self):
        if self.attempted:
            return
        if self.name.get() or self.secret.get():
            self.note.configure(text="凭据有未保存的输入，请先保存。")
            return
        try:
            scope = get_origin()
            address = Target(channel=self.channel, address=self.address.get()).address
            load_delivery(scope).check(self.channel, address)
        except Exception:
            self.note.configure(text="请先配置通道，检查收件手机号或邮箱。短信限大陆 11 位手机号。")
            return
        detail = "短信可能产生费用。" if self.channel == "phone" else ""
        if not messagebox.askokcancel("确认本人收件地址",
                f"通过{LABELS[self.channel]}向以下地址发一次 RoomGuard 测试码？\n\n{address}\n\n"
                f"{detail}请确认由你本人收取。不会创建账号。", default="cancel"):
            return
        origin.configure(state="readonly")
        self.attempted = True
        for box in (self.name, self.secret, self.save_button, self.address, self.send_button, self.change):
            box.configure(state="disabled")
        self.salt = secrets.token_bytes(32)
        self.deadline = monotonic() + 300
        self.tries = 5
        self.ref = uuid4().hex
        self.note.configure(text="正在联系所选通道，请等待。不会自动重发。")
        record(self.channel, "requested")
        self.pending = workers.submit(deliver, scope, self.channel, address, self.ref, self.salt)
        self.poll()

    def poll(self):
        if not self.pending.done():
            root.after(150, self.poll)
            return
        status, self.digest = self.pending.result()
        self.pending = None
        record(self.channel, status)
        self.note.configure(text={
            "accepted": "通道已受理。请在 5 分钟内填入刚收到的 RoomGuard 测试码。",
            "uncertain": "受理待核对，请勿重发。关联号 " + self.ref,
            "refused": "通道已拒绝。请在供应商后台核实权限、签名模板及额度。",
            "smtp_auth_failed": "Gmail 未接受认证。请检查发件邮箱和新应用专用密码。",
            "smtp_connection_failed": "Gmail 连接失败，请检查邮件服务和本机网络。",
            "smtp_format_error": "邮件客户端编码错误，未完成发送。",
            "network_error": "无法建立安全连接，请检查服务电脑网络和证书。",
            "unavailable": "未能连接或完成发送，请检查服务网络和配置。",
        }[status])
        if self.digest is not None:
            self.confirm.configure(state="normal")
            self.code.focus_set()

    def verify(self):
        if self.digest is None:
            return
        code = self.code.get().strip()
        self.code.delete(0, "end")
        if monotonic() >= self.deadline:
            result, note = "expired", "验证码已过期，未确认送达。"
        elif not re.fullmatch("[0-9]{6}", code):
            self.note.configure(text="请填写 6 位数字。")
            return
        elif hmac.compare_digest(self.digest, hmac.digest(self.salt, code.encode("ascii"), hashlib.sha256)):
            result, note = "verified", LABELS[self.channel] + "已实际收到并核对成功。"
        else:
            self.tries -= 1
            if self.tries:
                self.note.configure(text=f"验证码不匹配，剩余 {self.tries} 次。")
                return
            result, note = "exhausted", "已达尝试上限，未确认送达。"
        self.digest = self.salt = None
        self.confirm.configure(state="disabled")
        self.note.configure(text=note)
        record(self.channel, result)


def get_origin():
    return Settings("", secrets.token_bytes(32), origin.get().strip()).origin


def close():
    if any(c.pending for c in channels):
        messagebox.showinfo("RoomGuard", "发送正在进行，请等待通道返回。")
        return
    record("window", "closed")
    workers.shutdown(wait=False)
    root.destroy()


TRACE = None
if __name__ == "__main__":
    if len(sys.argv) == 2 and re.fullmatch("[a-f0-9]{32}", sys.argv[1]):
        folder = BASE / ".local"
        if folder.is_symlink() or folder.is_junction():
            raise SystemExit(1)
        folder.mkdir(exist_ok=True)
        TRACE = folder / ("delivery-" + sys.argv[1] + ".log")
        TRACE.touch(exist_ok=False)
    root = tk.Tk()
    root.title("RoomGuard · 验证实际送达")
    root.option_add("*Font", ("Microsoft YaHei UI", 10))
    theme = ttk.Style(root)
    theme.configure(".", font=("Microsoft YaHei UI", 10))
    body = ttk.Frame(root, padding=20)
    body.pack(fill="both", expand=True)
    ttk.Label(body, text="RoomGuard", font=("Microsoft YaHei UI", 17, "bold"),
              foreground="#087568").pack(anchor="w")
    ttk.Label(body, text="在下方分别验证短信和邮件。已保存的通道只需填写收件地址。").pack(anchor="w")
    head = ttk.Frame(body)
    head.pack(fill="x", pady=(12, 4))
    ttk.Label(head, text="服务 HTTPS 地址").pack(side="left", padx=(0, 10))
    origin = ttk.Entry(head, width=42)
    origin.insert(0, os.environ.get("ROOMGUARD_WEB_ORIGIN") or "https://localhost")
    origin.pack(side="left", fill="x", expand=True, ipady=3)
    ttk.Label(body, text="仅供本机测试可保留默认地址。正式服务需使用相同地址，首次保存后锁定。").pack(anchor="w")
    tabs = ttk.Notebook(body)
    tabs.pack(fill="both", expand=True, pady=(14, 8))
    workers = ThreadPoolExecutor(max_workers=2)
    channels = [Channel(tabs, k) for k in ("phone", "email")]
    origin.bind("<FocusOut>", lambda event: [c.refresh() for c in channels])
    ttk.Label(body, text="只填写本窗口刚发送的 RoomGuard 测试码。不要把凭据或验证码发到聊天里。").pack(anchor="w")
    root.protocol("WM_DELETE_WINDOW", close)
    root.update_idletasks()
    root.geometry(f"+{max(0, (root.winfo_screenwidth()-root.winfo_reqwidth())//2)}+"
                  f"{max(0, (root.winfo_screenheight()-root.winfo_reqheight())//2-20)}")
    root.lift()
    root.attributes("-topmost", True)
    root.after(900, lambda: root.attributes("-topmost", False))
    channels[0].address.focus_set()
    record("window", "ready")
    root.mainloop()
