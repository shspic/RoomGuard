# RoomGuard

2026-10-18 当前为 iPhone 14 Pro Max / iOS 18.1 本地音频原型阶段 B。本人手动运行的[首次 macOS 构建](https://github.com/shspic/RoomGuard/actions/runs/39087894981)已成功，Swift 原生模块已编译，未签名真机 IPA 已下载并校验。签名、安装和全部录音真机项目仍待验证。用法见 [移动端说明](apps/mobile/README.md) 和 [阶段 B 构建与安装](DocuS/iPhone原型阶段B构建与安装.MD)，十二项标准保留在 [阶段 A](DocuS/iPhone原型阶段A评估与安装路线.MD)。零美元预算未调整，没有启用付费或新增重跑；实际账单仍由本人核查。下述已有业务服务与 Web 暂缓扩展。

项目按原始 PRD 逐步实现完整 V2.0。目前已有账户、设备配对、状态与命令服务及 Web 业务控制台；iOS 本地采集原型已通过原生编译，运行与真机仍待验证。跨平台加密存档、实时音频、声音分类及推送仍待实现及核证，当前不能作为全天监测产品使用。

## 本地启动

在项目根目录使用 Python 3.12。已有 `.venv` 可直接复用；新环境先运行以下命令。

```powershell
python -m venv .venv
.venv\Scripts\python.exe -m pip install -r services\api\requirements.lock
$env:PYTHONPATH="$PWD\services\api"
.venv\Scripts\python.exe -m roomguard.cli init-db
.venv\Scripts\python.exe -m roomguard.cli create-user --username roomguard
.venv\Scripts\python.exe -m uvicorn roomguard.main:create_app --factory --host 127.0.0.1 --port 8000
```

创建账户时交互输入至少 12 位密码，不在命令行、文档或日志中记录密码。开发数据库默认为项目 `.data/roomguard.db`。这是初始数据库创建流程，尚无跨版本升级迁移或生产恢复演练。

另开终端进入 Web 目录。

```powershell
cd apps\web
npm ci --ignore-scripts
npm run dev
```

打开 `http://127.0.0.1:5173` 并登录自己创建的账户。新账户没有设备，控制台不会生成演示设备。尚无移动客户端时，配对材料不能代替真实手机配对，更不能启动麦克风。页面显示状态时间，未收到实际设备确认时命令显示等待或超时。

## 配置与接口

- `ROOMGUARD_DATABASE_URL` 指定开发 SQLite 或 `postgresql+psycopg://` 数据库，密码通过本机安全环境配置传入。
- `ROOMGUARD_PRODUCTION=1` 要求 PostgreSQL 与明确 HTTPS 来源；这项校验不代表生产部署、TLS 入口或媒体服务已经交付。
- `ROOMGUARD_TRUSTED_ORIGINS` 为逗号分隔的完整主控来源，默认只允许本机 8000 和 5173。
- 开发 API 文档在 `http://127.0.0.1:8000/docs`，静态契约在 [OpenAPI](contracts/openapi.json)。设备和主控通道说明见 [API 与设备协议](DocuS/API与设备协议说明.MD)。

Web 当前使用 Vite 开发代理访问同源 `/v1`，生产静态站点与反向代理尚未配置。禁止把开发服务直接暴露公网或用真实音频作合成测试。

## 检查与证据

```powershell
.venv\Scripts\python.exe -m pytest tests\api
cd apps\web
npm run build
```

服务测试使用合成账户和设备，不接触麦克风。真实 PostgreSQL 检查由 `tests/api/run_postgres.py` 使用隔离、仅回环监听的测试容器；既有 R001 证据已保存，脚本当前采用固定轮次路径，重新执行前需增加轮次以保留历史。它只停止自己创建的容器，不删除容器或数据。

在 Windows 受限沙箱中，异步测试可能被回环 socket 权限阻止，应先确认环境原因，不能将尚未执行的断言标为通过。已完成范围、证据及必要独立审计见 [执行动态文档](DocuS/执行动态文档.MD)。

## 手机兼容与苹果开发

界面计划跨 Android/iOS 共用，应用读取系统和权限后适配，具体最低版本随已采用依赖锁定。不能保证所有历史、未来系统或被厂商限制的后台行为。

Mac 是苹果电脑，Xcode 是苹果用于构建、签名和测试 iPhone 应用的开发工具。用户无 Mac，本轮已通过标准云端 macOS/Xcode 完成编译。接下来在 Windows 使用本人普通 Apple ID 签名、USB 安装并验证；不需要为这条测试路线购买 Mac。Android、Web 和后端等待本地 iPhone 原型通过后再接续。

原始需求由用户维护，所有产品进度以 [执行动态文档](DocuS/执行动态文档.MD) 为唯一状态账。本地运行与构建不依赖公共提示词库或外部参考工程。
