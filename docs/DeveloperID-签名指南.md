# Dòng 正式签名与锁屏扩展验证 · 操作文档

> 目标：把 Dòng 从 ad-hoc 签名换成 **Developer ID 签名 + 公证**，然后验证锁屏扩展（`DongLockScreen.appex`）能否被系统稳定注册。
>
> 这份文档分两部分：
> - **你做的**：第 1–5 步，在开发者后台和钥匙串里操作，涉及私钥，必须在本机完成
> - **我做的**：第 6 步之后，拿到证书名和 Team ID 就能接手
>
> 全程不要把手里的 `.p12`、App 专用密码、`.p8` 密钥发到任何聊天窗口里。

---

## 0. 前置条件

- 已加入 Apple Developer Program（付费账号）
- 本机装了 Xcode Command Line Tools：`xcode-select -p` 有输出
- 确认工具链：

```bash
xcrun --find notarytool && codesign --version | head -1
```

两个都正常再往下走。

---

## 1. 生成 CSR（证书签名请求）

1. 打开「钥匙串访问」→ 菜单「证书助理」→「从证书颁发机构请求证书…」
2. 填写：
   - 用户电子邮件地址：你的 Apple ID
   - 常用名称：建议 `Dòng Developer ID`
   - CA 电子邮件地址：留空
   - 选择「**存储到磁盘**」
3. 保存为 `CertificateSigningRequest.certSigningRequest`

> 关键点：**私钥留在这台机器的钥匙串里**，CSR 只是公钥部分。后续证书必须和这把私钥配对才有用。

---

## 2. 在开发者后台创建证书

1. 打开 https://developer.apple.com/account → **Certificates, Identifiers & Profiles**
2. 左侧 **Certificates** → 右上角 **+**
3. 选择 **Developer ID Application** → Continue
4. 上传第 1 步生成的 CSR → Continue
5. 点 **Download** 下载 `.cer`

> 别选错：`Apple Development` 用于本地调试、`Mac Installer Distribution` 用于 pkg 安装器，都不是我们要的。
> 必须是 **Developer ID Application**（用于直接分发的 .app / .dmg）。

---

## 3. 安装证书并验证私钥

1. 双击下载的 `.cer`，装进「登录」钥匙串
2. 打开「钥匙串访问」→ 左侧「我的证书」→ 找到 `Developer ID Application: 你的名字`
3. 点它左边的三角展开 —— **下面必须挂着一把私钥**

   ```
   ▼ Developer ID Application: 你的名字 (TEAMID)
       └─ 私钥
   ```

   只有证书、没有私钥，说明 CSR 不是在这台机器生成的。

4. 命令行验证：

```bash
security find-identity -v -p codesigning
```

期望输出类似：

```
  1) 3A4B5C6D... "Developer ID Application: 你的名字 (TEAMID)"
     1 valid identities found
```

- 有这一行 → 继续第 4 步
- 显示 `0 valid identities found` → 私钥没装对，回到第 1 步确认 CSR 来源

**把这一整行记下来**，第 6 步要用。

---

## 4. 存公证凭据（只需一次）

### 4.1 生成 App 专用密码

1. 打开 https://appleid.apple.com → 登录
2. 「登录与安全」→「App 专用密码」→ 生成
3. 标签填 `dong-notary`，得到形如 `abcd-efgh-ijkl-mnop` 的字符串

### 4.2 存进钥匙串

```bash
xcrun notarytool store-credentials dong-notary \
  --apple-id "你的 Apple ID" \
  --team-id  "你的 Team ID" \
  --password "abcd-efgh-ijkl-mnop"
```

Team ID 位置：developer.apple.com → 右上角 **Membership details** → **Team ID**（10 位字母数字）。

### 4.3 验证凭据

```bash
xcrun notarytool history --keychain-profile dong-notary
```

返回一个列表（哪怕是空的）就说明凭据有效。报 401 表示密码错或已失效。

> 备选方案：用 App Store Connect API Key（`.p8` + Key ID + Issuer ID），更适合以后接 CI。
> 本文档走 App 专用密码这条更简单的路。

---

## 5. 自检

```bash
cd ~/WorkBuddy/2026-10-28-20-09-11/video-wallpaper
./sign-notarize.sh --check
```

四个小节都要通过：

| 检查项 | 期望 |
|---|---|
| [1] 工具链 | xcrun / notarytool / codesign 全部 ✓ |
| [2] 签名证书 | 找到 Developer ID Application |
| [3] 公证凭据 | profile `dong-notary` 有效 |
| [4] 待签产物 | 找到 `build/VideoWallpaper.app`，架构含 arm64 |

有 ✗ 就先补齐，别急着进第 6 步。

---

## 6. 重签 Dòng（这一步交给 Agent）

你只需要提供两条**公开信息**：

- 证书全名：`Developer ID Application: 你的名字 (TEAMID)`
- Team ID：`XXXXXXXXXX`

Agent 会执行以下动作（对应 `sign-notarize.sh`）：

1. 签内嵌二进制：`Contents/Resources/bin/yt-dlp`、`ffmpeg`（带各自 entitlements）
2. 签锁屏扩展：`Contents/Extensions/DongLockScreen.appex`（带 `app-sandbox`）
3. 签主程序 `VideoWallpaper.app`（`--options runtime`，不用 `--deep`）
4. 打包 zip → 公证 App → 装订票据
5. 打包 DMG → 签 DMG → 公证 DMG
6. `spctl` 终检，期望从 `rejected` 变成：

```
accepted
source=Notarized Developer ID
origin=Developer ID Application: 你的名字 (TEAMID)
```

> 签名顺序必须是「先里后外」：内嵌二进制 → 扩展 → 主程序 → DMG。顺序错会导致公证 `Invalid`。

---

## 7. 关键验证：扩展注册是否变稳

**这一步决定锁屏动态能不能做成正式功能。**

1. 重启一次 Mac
2. 重启后立刻检查扩展是否被拉起：

```bash
pgrep -fl DongLockScreen
```

3. 两种结果：

| 结果 | 含义 | 下一步 |
|---|---|---|
| **有输出** | 签名就是根因，注册稳定了 | 开 `dynamicLockScreen` → 系统设置选壁纸 → 锁屏实测 |
| **没输出** | 签名不是根因，问题在 ExtensionKit 注册机制 | 需另找方案：App 侧调 ExtensionKit 注册 API，或放弃该特性 |

4. 进一步确认注册状态：

```bash
# 扩展日志（有 INIT / ACQUIRE 说明被加载过）
tail -20 ~/Library/Containers/com.zhanghangshuo.dong.lockscreen/Data/Library/Caches/phosphene-extension.log
```

---

## 8. 完整链路验证（仅在注册稳定后）

1. 壁纸库 → 设置 → 自动暂停 → 打开「锁屏动态播放（视频）」
2. 弹窗点「打开墙纸设置」
3. 系统设置 → 墙纸 → **Dòng — 视频壁纸** → 选中当前视频
4. 锁屏 30 秒，确认持续播放
5. 确认桌面由 Dòng 自绘、没有重复解码（设置里 `pauseWhenOccluded=true` 应让桌面暂停）

---

## 9. 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| `0 valid identities found` | 私钥不在本机 | 回生成 CSR 的机器导出 `.p12` 再导入 |
| `notarytool` 401 | App 专用密码错误或已撤销 | 重新生成一个，重跑 `store-credentials` |
| 公证 30 分钟仍 `In Progress` | Apple 服务排队 | 等，或 `notarytool log <id>` 看进度 |
| 公证 `Invalid` | 内嵌二进制未签名 / 带 nonfree 组件 / 缺 `--options runtime` | 看 `xcrun notarytool log <id> --keychain-profile dong-notary` |
| `spctl` 仍 rejected | 票据没装订 | `xcrun stapler staple <目标>` |
| 扩展仍不加载 | ExtensionKit 注册问题，非签名 | 见第 7 步判定，转 App 侧注册方案 |
| 锁屏播一小会就停 | `alwaysPauseDesktop=true` | 必须改 `false` + `pauseWhenOccluded=true`（已在代码里修正） |
| 锁屏和桌面不是同一段 | 条目 id 每次新建 UUID | 已改固定目录 `D0D00000-…` + `lock.mp4` |

---

## 10. 安全红线

- `.p12`、App 专用密码、`.p8` 私钥**永远不要发到聊天/邮件/仓库**
- 证书私钥只留在本机钥匙串
- 公证凭据存在钥匙串条目 `dong-notary`，不落盘明文
- 如果怀疑泄露：developer.apple.com 撤销证书、appleid.apple.com 撤销 App 专用密码

---

## 附：本机当前状态（2026-11-25）

| 项 | 状态 |
|---|---|
| Dòng 签名 | ad-hoc（`TeamIdentifier=not set`） |
| 锁屏扩展 | 代码已集成，`dynamicLockScreen=false`（默认关闭） |
| 桌面壁纸 | `com.apple.wallpaper.choice.image`（静态帧） |
| 分发状态 | 未公证，`spctl` 为 rejected |
