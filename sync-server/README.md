# Dòng 同步服务

给「壁纸跟着账号走」用的最小后端。零依赖，一个 Node 进程 + 一个目录。

## 它做什么

- 邮箱 + 密码登录（scrypt 加盐，不存明文）
- 每个账号一份壁纸清单（文件名、大小、sha256、顺序、网页壁纸地址）
- 壁纸文件本身也存着（换设备时直接下载，不依赖原链接还活着）
- 每账号默认 2 GB 配额，单文件上限 512 MB

不做什么：不记录你的使用行为（那是 App 里另一套匿名统计，可以单独关掉）。

## 跑起来

```bash
cd sync-server
node server.js            # 监听 :8787，数据写到 ./data
```

首次运行会建 `data/`，直接 `tar` 走就是完整备份。

### 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `SYNC_PORT` | `8787` | 监听端口（优先读这个，托管平台注入的就是它） |
| `PORT` | `8787` | 兼容写法，`SYNC_PORT` 没设时生效 |
| `DATA_DIR` | `./data` | 数据目录 |
| `DONG_QUOTA_GB` | `2` | 每账号存储上限 |
| `DONG_MAX_ASSET_MB` | `512` | 单个壁纸文件上限 |
| `DONG_TOKEN_DAYS` | `60` | 登录有效期（天） |
| `DONG_STORAGE` | `disk` | 壁纸文件存哪：`disk` 本地磁盘 / `gateway` 官网存储网关 |
| `SYNC_GATEWAY_BASE` | `https://dongisgood.coze.site` | gateway 模式的网关卡地址（与官网同域） |
| `SYNC_INTERNAL_TOKEN` | 无 | gateway 模式的内部凭证，**由部署方注入，仓库里不存** |
| `DONG_GATEWAY_DOWNLOAD` | `redirect` | `redirect` 直接 302 给客户端直连对象存储；`pipe` 由本进程转发 |
| `DONG_GATEWAY_STRICT` | 未设 | 设 `1` 时，gateway 自检失败直接退出（默认只报错不退出） |
| `MAIL_PROVIDER` | 未设 | `console` 只打日志 / `smtp` 普通邮箱 / `resend` / `aliyun`；不设＝邮箱验证未开通（仍做域名真实性校验） |
| `MAIL_FROM` | 无 | 发信地址；`smtp` 模式不填时默认用 `MAIL_SMTP_USER` |
| `MAIL_FROM_NAME` | `Dòng` | 发件人显示名 |
| `MAIL_SMTP_HOST` | 无 | SMTP 服务器，如 `smtp.qq.com` / `smtp.163.com` / `smtp.gmail.com`（`MAIL_PROVIDER=smtp`） |
| `MAIL_SMTP_PORT` | `465` | SMTP 端口；**465 走隐式 TLS，其它端口（如 587）自动走 STARTTLS** |
| `MAIL_SMTP_USER` | 无 | 登录邮箱完整地址，如 `123456@qq.com`（`MAIL_PROVIDER=smtp`） |
| `MAIL_SMTP_PASS` | 无 | 邮箱**授权码**（不是登录密码），QQ/163 在邮箱设置里生成（`MAIL_PROVIDER=smtp`） |
| `MAIL_RESEND_KEY` | 无 | Resend API Key（`MAIL_PROVIDER=resend`） |
| `MAIL_ALIYUN_KEY_ID` / `MAIL_ALIYUN_KEY_SECRET` | 无 | 阿里云 AccessKey（`MAIL_PROVIDER=aliyun`，邮件推送 DirectMail） |
| `MAIL_ALIYUN_REGION` | `cn-hangzhou` | 阿里云邮件推送区域 |
| `MAIL_ALIYUN_TEMPLATE` | 无 | 阿里云控制台里建的发信模板 ID（阿里云要求用模板发信） |
| `MAIL_REQUIRE_CODE` | 跟随发信 | 设 `0` 可以「能发信但不强制验证码」，用于客户端还没升级时的过渡 |
| `MAIL_DEV_ECHO` | 未设 | 设 `1` 且 `console` 模式下，验证码接口会回显 `devCode`（**只能本地用**） |
| `ADMIN_TOKEN` | 无 | 发布后台的管理令牌；不设＝群发通知功能整体关闭（接口返回 503） |
| `PUBLIC_BASE_URL` | 取请求头 | 邮件里下载/退订链接的基地址；反代没带对 `X-Forwarded-*` 时要显式设 |
| `MAIL_UNSUB_SECRET` | 退回用 `ADMIN_TOKEN` | 退订链接的签名密钥；换掉会让旧退订链接失效 |

### 放到服务器上

最省事的三种：

1. **一台 VPS**：`node server.js` 挂 systemd，前面用 Caddy / Nginx 反代到 443。
   ```caddy
   sync.yourdomain.com {
       reverse_proxy 127.0.0.1:8787
   }
   ```
2. **Render / Railway / Fly.io**：Start Command 填 `node server.js`，
   挂一个持久卷到 `/data`，并把 `DATA_DIR=/data`。
3. **家里的 Mac / NAS**：同理，反代出去即可（注意上行带宽和电费）。

上线之后，把 App 的 `Info.plist` 里加一个键：

```xml
<key>SyncBaseURL</key>
<string>https://sync.yourdomain.com</string>
```

没填 `SyncBaseURL` 就退回 `ApiBaseURL`（现在指向官网）；两个都没有就视为未配置，
App 里「登录」会直接提示不可用，不会往猜的域名发密码。

## 存储模式

| 模式 | 壁纸文件位置 | 适用 |
|---|---|---|
| `disk` | `DATA_DIR/users/<uid>/assets/<id>.bin` | 联调用。**宿主磁盘可能被平台清理，别给真实用户用** |
| `gateway` | 官网内部网关 `/api/sync-storage/*` → 平台对象存储 | 正式环境 |

`gateway` 模式的几个行为：

- 上传：把入站请求**管道**给网关，边传边算 sha256，不落临时文件；返回的 key（形如 `sync/{uid}/{aid}_a6382452`）
  记在 `users/<uid>/assets.json`，assetId → key 一一对应
- 下载：向网关换 1 小时签名直链，再 **302** 给客户端，512MB 不经过本进程
- 覆盖上传：网关每次上传都会追加新 UUID，同名覆盖后旧对象会被主动删掉，不白占配额
- 删除：按映射找到 key 后删网关对象，同时清掉映射
- 用量：网关的 list 不返回文件大小，`/api/me` 的 `usedBytes` 改为按清单里 `bytes` 汇总
- 启动自检：向网关发 `list?prefix=sync/selfcheck/`，失败时**日志明确报错 + `/healthz` 返回 503**，
  但默认**不退出进程**（托管平台会反复重启，日志反而更难查）；需要「起不来就别起」时设 `DONG_GATEWAY_STRICT=1`

## 快照与恢复

平台会清理 `/tmp`，而账号、令牌、清单、`assets.json` 都是本地 JSON——一清就全没了。
`snapshot.js` 把这些记账文件（**不含壁纸本体**）打包推到网关的 `sync-snapshots/` 命名空间：

| 变量 | 默认 | 说明 |
|---|---|---|
| `DONG_SNAPSHOT` | gateway 模式下开 | `0` 关闭，`1` 强制开 |
| `DONG_SNAPSHOT_INTERVAL_MIN` | `10` | 检查周期（只在有改动时真正上传） |
| `DONG_SNAPSHOT_KEEP` | `12` | 云端保留几份，推新删旧 |

- 启动后 30 秒补一份（本地有数据但云端没快照时的兜底）
- 写账号 / 令牌 / 清单 / 壁纸后只标 dirty，定时器统一上传，不会每写一次就传
- **启动时如果本地没有 `accounts.json`**，自动拉最近一份恢复；本地有数据时绝不覆盖
- 收到 SIGTERM / SIGINT 会尽量补一份再退出
- 快照里有密码 hash 和令牌，**只走内部鉴权通道，不写日志、不进错误信息**

## 设备与恢复码

- 每台设备的令牌记录带 `device` / `createdAt` / `lastSeen`，设备名由客户端用
  `x-device-name` 头上报（**百分号编码**，中文电脑名也能过反代）
- `lastSeen` 只在内存更新，60 秒落一次盘，避免每条请求都写文件
- 恢复码是 16 位、去掉 `0/O/1/I/L` 的字母数字，形如 `X4N4-QEEF-W4SS-YZHT`；
  **一次性**，用掉即失效，重新生成会让旧码立刻作废
- 用恢复码重设密码后，该账号**所有设备下线**

## 限流

内置一层很粗的按 IP 限流，防止公网被撞库：

| 接口 | 上限 |
|---|---|
| `POST /api/auth/register` | 5 次 / 分钟 / IP |
| `POST /api/auth/email/code` | 6 次 / 分钟 / IP；另有同地址 60 秒冷却 + 每小时 5 封 |
| `POST /api/auth/login` | 12 次 / 分钟 / IP |

超了返回 `429 {"error":"试得太快了，等一分钟再试"}`。

**必须让反代透传 `X-Forwarded-For`**：服务端优先用它判断客户端 IP，
否则所有请求都来自反代自己的地址（`127.0.0.1`），5 次注册之后会把所有人一起挡住。

## 接口

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/healthz` | 探活 |
| GET | `/api/auth/config` | 公开配置 `{mail, mailCodeRequired}`，客户端据此决定要不要显示验证码输入框 |
| POST | `/api/auth/email/code` | 发邮箱验证码 `{email,purpose:"register"\|"reset"}`；同地址 60 秒一次、每小时 5 封；未开发信返回 501 |
| POST | `/api/auth/register` | `{email,password,code?}` → `{token,...}`；域名必须能收信，开了发信还必须带验证码 |
| POST | `/api/auth/login` | 同上 |
| POST | `/api/auth/logout` | 作废当前 token |
| GET | `/api/auth/profile` | 昵称 / 是否设置过头像 |
| PUT | `/api/auth/profile` | 改昵称 `{displayName}`（≤20 字） |
| GET | `/api/auth/avatar` | 取头像（gateway 下 302 到签名直链） |
| PUT | `/api/auth/avatar` | 上传头像（PNG ≤512KB，客户端已裁成 256×256） |
| DELETE | `/api/auth/avatar` | 移除头像 |
| GET | `/api/auth/sessions` | 登录设备列表（设备名 / 创建时间 / 最近活跃 / 是否当前） |
| DELETE | `/api/auth/sessions?id=<8位>` | 踢掉某台设备；`id=others` 表示除当前这台全踢 |
| GET | `/api/auth/recovery` | 恢复码状态 `{hasRecovery, createdAt}` |
| POST | `/api/auth/recovery` | 生成恢复码，返回明文（只此一次），服务端存 scrypt 哈希 |
| DELETE | `/api/auth/recovery` | 移除恢复码 |
| POST | `/api/auth/recovery/reset` | 用 `{email, code, newPassword}` 重设密码，**不需要登录**；成功后清空恢复码并踢掉所有设备 |
| POST | `/api/auth/password` | 改密码 `{oldPassword,newPassword}`；成功后作废其它设备令牌，当前设备保留 |
| GET | `/api/me` | 邮箱、配额、已用字节 |
| GET | `/admin/notify` | 发布后用的「发更新通知」小页面（纯前端，动作都要管理令牌） |
| POST | `/api/admin/notify` | 群发更新通知 `{version,build,notes,dryRun?,limit?,force?}`；同一版本只发一次 |
| GET | `/api/admin/notify-status?id=` | 群发进度 `{total,sent,failed,done,current,errors}` |
| GET | `/api/mail/unsubscribe?u=&t=` | 退订链接（邮件里点一下即生效，免登录） |
| GET | `/api/sync/manifest` | 清单（含 `rev`） |
| PUT | `/api/sync/manifest` | 写清单，带 `if-match: <rev>`，对不上返回 409 |
| PUT | `/api/sync/asset/:id` | 上传壁纸（octet-stream）；支持分片，见下 |

### 分片上传（大文件）

平台公网入口对**单个请求体**有 ~16MB 硬限（20MB 起 413，实测 18MB 也会被拒），
而壁纸动辄 60MB。所以大于 8MB 的文件由客户端切片送，服务端自己拼：

```
PUT /api/sync/asset/:id
  x-chunk-index: 0            # 第几片，从 0 开始
  x-chunk-total: 9            # 一共几片
  x-total-bytes: 69206016     # 整份文件大小（单片只有 8MB，配额按这个算）
  x-content-length: 8388608   # 这一片的字节数
```

- 非最后一片返回 **202** `{received, total, bytes}`，最后一片返回 **200** `{id, bytes, sha256}`
- 三个 `x-chunk-*` 头都没有 = 整份 PUT，行为和以前完全一样
- 第 0 片会先删掉旧的 `.part` 残片：**不做断点续传**，重传从零开始
  （几 MB 到几十 MB 的文件，重传比维护 offset 协议划算）
- 配额只在第 0 片核一次，否则「净增量」会把同一个文件重复算
- `disk` 模式拼完原地改名；`gateway` 模式拼完再把整文件推给网关
- 客户端会先读 `/healthz` 的 `chunked` 字段，**探不到就退回「只传 ≤16MB」的老口径** ——
  新客户端把分片打给旧服务端，旧服务端会把每片当成一整份文件写，最后一圈 200 但内容只剩最后一片
| GET | `/api/sync/asset/:id` | 下载壁纸 |
| DELETE | `/api/sync/asset/:id` | 删除（客户端删壁纸后回收配额） |

`id` 规则：视频是 `v-<文件名>`，网页壁纸是 `w-<stream id>`。清单里的删除是墓碑
（`deleted: true`），保留 30 天，避免另一台设备把刚删的又推回来。

## 安全边界

- 密码用 `scrypt`（N=16384 默认）加盐，`timingSafeEqual` 比对
- token 是 32 字节随机数，服务端只存它的 sha256；有效期 60 天
- 所有壁纸读写都带 `authorization: Bearer`，且只能碰自己 `userId` 目录下的文件
- 上传路径做白名单清洗（`[A-Za-z0-9._-]`），杜绝 `../`
- 没有管理员接口、没有跨账号读取

## 已知限制（v1 有意为之）

- 冲突策略是「谁更新谁赢」，不保留历史版本
- 重命名等于删一条加一条（App 用文件名当身份），会重新上传一次
- 没有邮箱验证 / 找回密码；账号在服务端 `data/accounts.json` 里，忘了密码得手工删那条重注册
- 不加密存储：文件在服务器磁盘上是原样 mp4（传输靠 HTTPS）
