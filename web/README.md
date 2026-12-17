# RoomGuard 收听台 · Web 0.1.0

本页记录已确认的历史演示。联机候选请用[项目入口](../README.md)和[操作手册](../DocuS/发布准备与操作手册.MD)，在浏览器打开后端同源 HTTPS 根路径。

## 打开和停止

直接用 Windows 上的 Chrome 或 Edge 打开 [index.html](index.html)。保留同级 `build` 目录，无需登录、服务端或安装开发工具。先调低音量，点「连接并收听」试播 12 秒循环合成雨声。按「结束收听」或关闭标签页即可停播。刷新后恢复默认示例。

手机、连接、报告、异常、在线保存和所有时刻均为演示数据。播放由浏览器实际执行，波形来自这段合成声音。不会开麦、读取用户文件、生成录音或连接设备。波形不代表房间里有声音。切换场景会改变示例状态，可能结束当前播放。

## 开发与恢复


当前构建使用 Node.js 24.15.0 和 npm 11.17.0。在项目根执行下列命令可用现有依赖重建预览。输出覆盖本项目 `web/build` 中的编译文件。若在全新工作副本中缺依赖，先在 `web` 目录执行 `npm ci --ignore-scripts --no-audit --no-fund` 从锁文件还原依赖。

```powershell
Set-Location -LiteralPath web
npm run build
```

页面空白时，检查同级 `build/roomguard.js` 和 `build/roomguard.css` 是否齐全，允许本地脚本后重新打开。没有声音时，先确认在「正常收听」演示，点击收听，再检查页面音量、标签静音与系统输出设备。拒绝播放时可按提示重试。所有示例都不需要授予麦克风权限。

[第三方声明](THIRD_PARTY_NOTICES.txt) · [打包声明](build/roomguard.js.LEGAL.txt)
