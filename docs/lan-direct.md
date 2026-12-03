# Osmium 局域网直连（LAN Direct）协议

- 状态：协议文档（v0.1 草案，仅定义协议，不含实现）
- 基线代码：`Kiva007/Osmium` fork，`master` 提交 `9a80da0`，版本 `1.1.2`
- 适用角色：控制端（Client，发起方）与被控端（Host，接受方）
- 本阶段适配：Win → Win、Android → Win；Android 只做控制端，Windows 做被控端

本文档只描述“云端信令缺席时，两端如何在局域网内完成同一套会话”。
所有消息格式、字段名、密码学原语、超时取值，凡无特别说明，均直接沿用
云端模式的现有实现；凡必须新增或改变的行为，会在正文和附录 A 中逐条标出，
不得在实现时无声改动。

---

## 1. 目标与非目标

### 1.1 目标

- 在同一局域网内，不依赖 `wss://osmium.fufu.skin` 信令服务器和账号 HTTP API，
  完成发现、握手、认证、版本检查、候选交换、媒体直连、会话结束全流程。
- 局域网模式是**显式可选模式**：用户在连接页主动选择“局域网”并指定目标
  （从发现列表选一台，或手动输入 `IP:端口`）后才进入本协议；
  不做任何静默探测、不做开机自动切换。
- 控制端与被控端之间只交换云端协议已有的 JSON 消息（见第 3 节），
  认证与媒体密钥推导与云端完全相同（见第 6、8 节），以便两端复用现有
  `SignalingClient` / `P2PCoordinator` / `P2PCoordinator.HostSession` 的解析与状态机。

### 1.2 非目标

- **云端默认行为不变**：默认仍走 `wss://osmium.fufu.skin`；局域网模式关闭时，
  本文档的任何代码路径不得被执行，现有云端流程一字不改。
- **不做自动 fallback**：局域网连接失败时，不得自动改走云端重试；
  失败原因直接展示给用户，由用户决定是否改用云端连接。
- **不做设备列表同步**：没有账号、没有服务器端设备目录；发现列表只来自
  本局域网内的实时广播（第 4 节），关掉即消失，不持久化、不跨网段同步。
- **不做远程开机中继**：Wake-on-LAN（`src/Osmium.Core/Services/WakeOnLanService.cs`
  已有实现）不在本协议范围内；已关机的设备不会出现在发现列表里。
- **不做网页端**：本阶段只有 Windows 控制端/被控端与 Android 控制端。
- **不做中继**：局域网模式下没有 STUN、没有云中继（`relay_fallback`、
  `CloudRelayTransport` 均不启用）；直连失败即本次连接失败（见第 8.4 节）。

### 1.3 角色与平台矩阵

| | Windows 被控端 | Windows 控制端 | Android 控制端 |
|---|---|---|---|
| 本阶段 | 支持 | 支持 | 支持 |
| 后续再议 | — | — | Android 被控端不在本阶段 |

Android 端协议实现以 `mobile/lib/services/signaling/signaling_client.dart`
与 `mobile/lib/services/session/remote_session_controller.dart` 为准，
其握手步骤与 Windows 端一一对应（超时取值见第 5.6 节）。

---

## 2. 传输与端口

### 2.1 端口分配（已核实无冲突）

| 用途 | 协议 | 端口 | 说明 |
|---|---|---|---|
| 局域网信令 | TCP | **47800** | 被控端监听；控制端主动连接 |
| 发现广播 | UDP | **47801** | 被控端广播，被控端/控制端监听 |

核实方法：在基线提交上全文检索 `47800` / `47801`，无任何命中；
`SignalingServerOverride`（`src/Osmium.Core/Models/OsmiumSettings.cs:128`）
是给自建**云端**信令服务器用的，与本端口无关，本次不使用那条路。

### 2.2 局域网信令帧格式

- TCP 连接建立后，双方在该连接上交换与云端 WebSocket **完全相同的 JSON 文本消息**
  （`type` 与字段见第 3 节），唯一区别是成帧方式：
  - **每行一条 JSON，UTF-8 编码，行尾为 `\n`**（发送方可写 `\r\n`，接收方按行切分时容忍）。
  - 单行长度上限 **256 KiB**；超长行视为协议错误，立即关闭连接。
  - 接收方必须按行缓冲、逐行解析；不得假设一次 `Read` 就是一条完整消息，
    也不得把多行拼成一条消息解析。
  - JSON 解析失败时：记录一条不含消息内容的警告日志（见第 10 节），
    关闭该 TCP 连接，不回任何消息。
- 每条 TCP 连接**只服务一个会话**：握手开始即绑定该连接上第一个
  `connect_request` 的 `sessionId`；收到与该 `sessionId` 不符的消息直接丢弃。
- 控制端是 TCP 主动连接方；被控端只接受、不主动连接。

### 2.3 超时与断开处理

- TCP 连接超时：控制端 `ConnectAsync` 超时 **5 秒**（局域网内建连应远快于此；
  超时即“对端不可达”，见第 9 节）。
- 握手各阶段超时见第 5.6 节；任一阶段超时，等待方关闭 TCP 连接、清理本地状态。
- 握手完成前 TCP 断开：视为本次连接流产；被控端必须释放已占用的会话位
  （否则下一次连接会误报 `HOST_BUSY`），控制端直接报“连接中断”。
- 握手完成后（`session_confirm` 双方确认后，见第 5.5 节），媒体走独立 UDP 传输，
  TCP 信令连接**保持打开**，用于 `session_end` 与会话内信令；
  此时 TCP 断开不等同于会话结束：媒体通道仍可继续，会话结束以 `session_end`
  消息或媒体通道超时为准；但任一方在 TCP 断开后应尽力补发一次 `session_end`。
- 会话结束后双方都应主动关闭 TCP 连接；不得复用该连接发起新会话
  （新会话必须重新建连并重新握手，`sessionId` 每次重新生成）。

---

## 3. 消息目录（与云端相同的 JSON）

下表只列出局域网模式使用的消息。字段名与云端实现一一对应；
“LAN 差异”列写明与云端发送/接收时不同的地方——差异的根本原因是：
**云端有服务器在中间改写字段**（例如把发送方的 `targetDeviceId` 改写成接收方
看到的 `clientDeviceId` / `hostDeviceId`），局域网没有中间人，
发送方必须直接发出接收方解析器期望的字段（详见附录 A 第 A.5 条）。

通用规则：

- 所有消息都有 `type`（string）与 `sessionId`（string）。
- `sessionId` 由控制端生成：16 字节密码学随机数的大写十六进制
  （`P2PCoordinator.cs:780-782`：`RandomNumberGenerator.GetBytes(16)` +
  `Convert.ToHexString`，即 32 个十六进制字符）；被控端收到后必须
  `Convert.FromHexString` 并校验长度为 16 字节，否则回 `BAD_TOKEN`
  （`P2PCoordinator.HostSession.cs:71-76`）。
- 凡云端实现中 `TryGetProperty` 带默认值的可选字段，局域网同样按“缺失即默认值”处理；
  凡解析器用 `GetProperty` 直接取的必填字段，局域网发送方必须提供，缺失即协议错误。
- **局域网消息中禁止出现以下云端字段**：`ltoken`、`sameAccountConnect=true`、
  `sameAccountVerified`、`sameAccountAuthSecret`、`controllerUserId`、
  `observedClientIp`、`challenge`（验证码对象）。出现即按协议错误关闭连接
  （被控端不得接受同账号免码路径，见第 6.1 节）。

### 3.1 `connect_request`（控制端 → 被控端）

云端发送方：`SignalingClient.SendConnectRequestAsync`
（`SignalingClient.cs:1153-1177`）；Dart：`signaling_client.dart:847`。

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"connect_request"` |
| `sessionId` | string | 是 | 32 字符十六进制（见上） |
| `targetDeviceId` | string | 是 | 被控端设备 ID（9 位数字，见第 3.8 节） |
| `clientDeviceId` | string | 是（LAN 新增） | 控制端自己的设备 ID；云端无此字段，由服务器注入，LAN 必须由发送方提供 |
| `clientName` | string | 是 | 控制端设备名 |
| `clientVersion` | string | 是（LAN 新增） | 控制端版本号，如 `"1.1.2"`；供被控端做本地版本检查（第 7 节） |
| `clientPublicKey` | string | 是 | 控制端 ECDH P-256 公钥，SPKI DER 的 Base64 |
| `enableEncryption` | bool | 是 | 与被控端 `EnableEncryption` 必须一致，否则 `ENCRYPTION_MISMATCH` |
| `viewOnly` | bool | 否 | 缺失即 `false`；云端字段名为 `viewOnly`（发送时），解析侧为 `viewOnlyRequested`，LAN 沿用发送侧字段名 |
| `candidates` | array | 是 | 固定 `"[]"`；真实候选在握手后由 `bridge_candidates` 发送（与云端一致） |

LAN 禁止：`ltoken`（必须缺失或空字符串）、`sameAccountConnect`（必须 `false` 或缺失）。

### 3.2 `incoming_connect`（仅概念步骤，不在 LAN 线上传输）

云端由服务器把 `connect_request` 转成 `incoming_connect` 发给被控端
（解析见 `SignalingClient.Protocol.cs:483-531`）。局域网没有服务器，
被控端收到 `connect_request` 后，**在本地按同一字段含义构造等价事件**：

- `clientDeviceId` ← `connect_request.clientDeviceId`；`clientName`、
  `clientPublicKey`、`enableEncryption`、`viewOnlyRequested`（← `viewOnly`）、
  `candidates` 照搬；`sameAccountVerified` 恒为 `false`；
  `sameAccountAuthSecret` 恒为空；`observedClientIp` 由被控端填入 TCP 对端 IP
  （仅用于展示与日志，不得用于认证）。
- 被控端按 `P2PCoordinator.HostSession.cs:18-76` 的既有顺序做前置检查：
  `AllowRemoteControl`（`EffectiveAllowRemoteControl`）→ 是否已有活跃被控会话
  （`HOST_BUSY`）→ 加密设置一致性（`ENCRYPTION_MISMATCH`）→
  是否需要本机用户确认（`RequireApprovalDialog`，默认 `false`；
  局域网下同账号免确认不适用，有弹窗就一定弹）→ `sessionId` 合法性（`BAD_TOKEN`）。
  任一步失败即回 `connect_reject` 并关闭 TCP 连接。

### 3.3 `connect_challenge`（被控端 → 控制端）

云端发送方：`SignalingClient.SendConnectChallengeAsync`
（`SignalingClient.cs:1182-1197`）。

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"connect_challenge"` |
| `sessionId` | string | 是 | 与请求一致 |
| `hostDeviceId` | string | 是（LAN 新增） | 被控端自己的设备 ID；云端由服务器注入，LAN 必须由发送方提供（客户端解析器用 `GetProperty("hostDeviceId")` 直接取，缺失即解析失败） |
| `hostName` | string | 否 | 被控端设备名，缺失时客户端显示 `"Osmium Host"` |
| `hostPublicKey` | string | 是 | 被控端 ECDH P-256 公钥，SPKI DER 的 Base64 |
| `hostChallengeNonce` | string | 是 | 16 字节密码学随机数（`RandomNumberGenerator.GetBytes(16)`）的 Base64 |
| `enableEncryption` | bool | 是 | 被控端加密开关；与控制端不一致即本地失败 `ENCRYPTION_MISMATCH` |
| `webrtcSupported` | bool | 否 | 被控端是否支持 WebRTC；LAN 下缺失即按 `false` 处理（不强制 WebRTC，见第 8.5 节） |

LAN 禁止：`sameAccountAuthSecret`、`stunHost`、`stunPort`（STUN 在 LAN 下不用；
控制端收到也必须忽略，不得据此重建传输）。

### 3.4 `connect_auth`（控制端 → 被控端）

云端发送方：`SignalingClient.SendConnectAuthAsync`（`SignalingClient.cs:1224-1235`）。

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"connect_auth"` |
| `sessionId` | string | 是 | 与请求一致 |
| `clientDeviceId` | string | 是（LAN 新增） | 控制端自己的设备 ID；云端由服务器注入，LAN 必须由发送方提供（被控端解析器用 `GetProperty("clientDeviceId")` 直接取） |
| `authTag` | string | 是 | 32 字节 HMAC 标签的 Base64（算法见第 6.2 节） |

### 3.5 `connect_auth_verified`（被控端 → 控制端）

云端发送方：`SignalingClient.SendConnectAuthVerifiedAsync`
（`SignalingClient.cs:1238-1248`）。

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"connect_auth_verified"` |
| `sessionId` | string | 是 | 与请求一致 |
| `hostDeviceId` | string | 是（LAN 新增） | 被控端自己的设备 ID（客户端解析器用 `GetProperty("hostDeviceId")` 直接取） |
| `hostVersion` | string | 否 | 被控端版本号；**注意**：现有客户端解析器（`SignalingClient.Protocol.cs:577-586`）不读取该字段，LAN 下版本信息以 `version_check_result` 为准（见附录 A 第 A.2 条），本字段仅作冗余保留 |

### 3.6 `session_version_report` / `version_check_result`（版本检查，见第 7 节）

`session_version_report`（控制端 → 被控端），发送方
`SignalingClient.SendVersionReportAsync`（`SignalingClient.cs:1250-1258`）：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"session_version_report"` |
| `sessionId` | string | 是 | 与请求一致 |
| `version` | string | 是 | 控制端版本号；Windows 发 `AppVersionInfo.Current`，Dart 发 `OsmiumConstants.protocolVersion`（当前均为 `"1.1.2"`，见附录 A 第 A.8 条） |

`version_check_result`（被控端 → 控制端）：
**云端由服务器合成**（解析见 `SignalingClient.Protocol.cs:587-613`），
**局域网由被控端在本地合成**（附录 A 第 A.6 条），字段与云端完全相同：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"version_check_result"` |
| `sessionId` | string | 是 | 与请求一致 |
| `compatible` | bool | 是 | 被控端本地计算结果（见第 7 节） |
| `code` | string | 否 | 云端为数字错误码字符串；LAN 下不兼容时填 `"VERSION_INCOMPATIBLE"`，兼容时可缺失 |
| `clientVersion` | string | 是 | 回显控制端上报的版本 |
| `hostVersion` | string | 是 | 被控端自己的版本（`AppVersionInfo.Current`） |
| `reason` | string | 否 | 不兼容原因，如 `"Client 1.1.0 < minimum 1.1.1"` |
| `webrtc` | bool | 否 | LAN 下填 `false`（不强制 WebRTC；若双方协商启用则按实际填） |
| `stunHost` / `stunPort` | — | 禁止 | LAN 下不得提供；控制端收到也必须忽略 |

### 3.7 `bridge_candidates` / `bridge_ready`（候选交换，见第 8 节）

`bridge_candidates`（双方各发一次），发送方
`SignalingClient.SendBridgeCandidatesAsync`（`SignalingClient.cs:1261-1275`）：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"bridge_candidates"` |
| `sessionId` | string | 是 | 与请求一致 |
| `candidates` | array | 是 | 本端媒体传输（`Osmium_CreateTransport` 返回）的候选 JSON 数组；LAN 下只含私网 `host` 候选（见第 8.2 节） |
| `audioCandidates` | array | 是 | 音频传输的候选数组；无音频传输时为 `"[]"` |
| `transportCaps` | array | 是 | 固定 `["kcp-v1", "audio-sep-v2"]` |

`bridge_ready`（收到对方 `bridge_candidates` 后回发）：
**云端由服务器把一方的 `bridge_candidates` 转成发给另一方的 `bridge_ready`**
（解析见 `SignalingClient.Protocol.cs:680-714`），
**局域网由收到 `bridge_candidates` 的一方在本地合成并回发**
（附录 A 第 A.7 条），字段与云端完全相同：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"bridge_ready"` |
| `sessionId` | string | 是 | 与请求一致 |
| `peerDeviceId` | string | 否 | 回发方自己的设备 ID |
| `candidates` | array | 是 | 回发方自己的媒体候选数组（即它自己的 `bridge_candidates.candidates`） |
| `audioCandidates` | array | 是 | 回发方自己的音频候选数组 |
| `kcpEnabled` | bool | 否 | 回发方是否启用 KCP；缺失即 `false` |
| `relayToken` / `relayPath` / `audioRelayToken` / `audioRelayPath` | — | 禁止 | LAN 下无中继，一律留空/缺失；控制端收到非空值必须视为协议错误 |

### 3.8 `session_confirm` / `session_end`

`session_confirm`（双方各发一次，见第 5.5 节），发送方
`SignalingClient.SendSessionConfirmAsync`（`SignalingClient.cs:1284-1291`）：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"session_confirm"` |
| `sessionId` | string | 是 | 与请求一致 |

`session_end`（任一方 → 对方），发送方
`SignalingClient.SendSessionEndAsync`（`SignalingClient.cs:1329-1342`）
/ Dart `signaling_client.dart:922`：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `type` | string | 是 | `"session_end"` |
| `sessionId` | string | 是 | 与请求一致 |
| `targetDeviceId` | string | 是 | 对方设备 ID |
| `reason` | string | 是 | 结束原因，如 `"Client closed session"`；不得含访问码 |
| `role` | string | 否 | `"client"` / `"host"` |
| `failed` | bool | 否 | 是否异常结束；**关键**：控制端在 `bridge_ready` 之后失败时，必须发 `failed:true` 的 `session_end`，否则被控端会一直占着会话位、下次连接报 `HOST_BUSY`（`remote_session_controller.dart:302-303, 1626` 有同样注释） |

`session_established`（`sessionId` / `startedAt` / `clientDeviceId` / `hostDeviceId`）
是云端服务器在双方都发 `session_confirm` 后下发的消息，**局域网不发送**；
双方以收到对方的 `session_confirm` 作为“会话已建立”的本地信号
（实现上需要新增入方向 `session_confirm` 的处理，见附录 A 第 A.4 条）。

### 3.9 不在局域网使用的云端消息

以下消息局域网模式一律不发送、不解析，收到即按协议错误关闭连接：

- 注册/心跳/账号类：`register`、`heartbeat`、`account_*`、`account_force_disconnect`、
  `account_blacklist_user`；验证码 `challenge` 对象与 `AccountAuthRequired (2010)` 重试逻辑。
- 中继类：`relay_fallback`（无中继可 fallback，见第 8.4 节）。
- 快捷启动类：`quick_launch_*`（与账号/设备目录强相关，本阶段不支持）。
- `connect_accept`：云端备用握手路径，局域网握手只用 `connect_challenge`，
  不使用 `connect_accept`。
- WebRTC 信令 `webrtc_offer` / `webrtc_answer` / `webrtc_ice`：仅在双方协商启用
  WebRTC 时使用（见第 8.5 节），默认不启用；启用时字段与云端完全相同。

### 3.10 设备 ID 格式

沿用 `DeviceIdentity`（`src/Osmium.Core/Models/DeviceIdentity.cs`）：

- 设备 ID 是 9 位十进制数字（`GenerateDeviceId`：100,000,000–999,999,999），
  显示时按 `XXX XXX XXX` 分组（`FormatDeviceId`）。
- 线上传输与比较前必须 `NormalizeDeviceId`：只保留 ASCII 数字，其余字符全部去掉；
  规范化后长度不足 9 位即无效 ID。
- 被控端收到 `connect_request` 时，必须校验 `targetDeviceId` 规范化后等于本机设备 ID，
  否则回 `connect_reject`（`BAD_TOKEN` 或 `HOST_NOT_FOUND`，见第 9 节）并关闭连接。

---

## 4. 发现（UDP 广播）

### 4.1 原则

- 发现与信令分离：发现只解决“局域网里有哪些可连的被控端”，不做任何认证、
  不传输访问码、不建立会话。
- 只有**开启局域网模式的被控端**才广播；控制端只监听、不广播。
- 广播报文是 UDP 数据报，不是 TCP 信令消息；不得复用 47800 端口。

### 4.2 信标（Beacon）格式

被控端每间隔一段时间向 UDP 47801 发送一个 JSON 数据报（收到
`lan_discover` 时单播回包一次）：

```json
{
  "type": "lan_announce",
  "deviceId": "123456789",
  "deviceName": "DESKTOP-ABC",
  "ips": ["192.168.1.20"],
  "port": 47800,
  "version": "1.1.2",
  "allowRemote": true
}
```

| 字段 | 类型 | 说明 |
|---|---|---|
| `type` | string | 固定 `"lan_announce"`；其他 `type` 一律丢弃（Android 控制端为兼容也接受旧名 `"lan_host_announce"`，端口字段读 `tcpPort`，无则读 `port`） |
| `deviceId` | string | 被控端 9 位设备 ID |
| `deviceName` | string | 被控端设备名（`DeviceIdentity.DeviceName`，默认本机名） |
| `ips` | string[] | 被控端在该子网的私网 IPv4 地址列表；控制端用发送方地址建连 |
| `port` | number | 默认 `47800`（可改，见设置） |
| `version` | string | 被控端版本号（`AppVersionInfo.Current`）；控制端据此灰显不兼容版本 |
| `allowRemote` | bool | 被控端 `AllowRemoteControl` 当前值；为 `false` 时控制端仍可列出但置灰、不可点 |

### 4.3 发送规则

- 每个有私网地址的网卡各发一份：取该网卡的子网广播地址发送
  （仓库已有先例：`WakeOnLanService.cs:459-543` 按网卡枚举子网广播地址并逐个发送，
  失败时回退到 `255.255.255.255`；发现广播沿用同一做法）。
- `lanIp` 必须是该网卡的私网地址（`10/8`、`172.16/12`、`192.168/16`），
  不得填公网地址、回环地址或 `0.0.0.0`。
- 广播间隔：**3 秒**；报文建议加 16 字节随机 `nonce` 字段防重放累积
  （可选；控制端去重不依赖它）。
- 被控端关闭局域网模式或退出时，尽力再发一次 `allowRemote:false` 的信标
  （“再见”报文），控制端收到即移除该条目；发不发都不影响正确性，
  去重/过期机制（第 4.4 节）是最终保障。
- 信标不得包含访问码、设备密钥（`DeviceSecret`）、账号信息。

### 4.4 接收与去重

- 控制端在 UDP 47801 上监听（绑定 `0.0.0.0:47801`，`EnableBroadcast` 不需要；
  仅接收本机所在子网的广播）。
- 去重键：`deviceId` + `lanIp`；同一键的条目以后到的报文为准（刷新时间戳与字段）。
- 过期：**9 秒**（3 倍广播间隔）未收到同一键的新信标即移除该条目。
- 同一 `deviceId` 从多个 `lanIp` 出现时（如多网卡主机），各列一条，
  显示时标注 IP 以便用户区分。
- 列表排序：先按 `allowRemote`（可连在前），再按 `deviceName` 字母序；
  版本低于最低支持版本（`1.1.1`，见第 7 节）的条目置灰并标注“版本过低”。

### 4.5 手动输入

发现列表之外，连接页必须提供手动输入框：`IP:端口`（端口缺失即 `47800`）。
手动输入不经过发现，不校验信标；建连后握手流程与发现进入的完全一致。
手动输入的 IP 同样受第 10 节私网地址检查约束。

---

## 5. 握手时序

### 5.1 时序图

```
控制端 (Client)                         被控端 (Host)
    │                                        │
    │  TCP connect 192.168.1.20:47800         │
    │ ──────────────────────────────────────>│  ① 建连（5s 超时）
    │  connect_request                       │
    │ ──────────────────────────────────────>│  ② 前置检查（远控开关/忙/加密/sessionId）
    │  connect_challenge                     │
    │ <──────────────────────────────────────│  ③ 生成 hostPub + nonce(16B)
    │  connect_auth                          │
    │ ──────────────────────────────────────>│  ④ 验码（FixedTimeEquals）
    │  connect_auth_verified                 │
    │ <──────────────────────────────────────│  ⑤ 附 hostVersion
    │  session_version_report                │
    │ ──────────────────────────────────────>│  ⑥ 本地合成 version_check_result
    │  version_check_result                  │
    │ <──────────────────────────────────────│  ⑦ compatible=false 则同时发
    │                                        │     connect_reject(VERSION_INCOMPATIBLE)
    │  bridge_candidates (client)            │
    │ ──────────────────────────────────────>│  ⑧ 收到即回 bridge_ready(host 候选)
    │  bridge_ready (host)                   │
    │ <──────────────────────────────────────│
    │  bridge_candidates (host)              │
    │ <──────────────────────────────────────│  ⑨ 收到即回 bridge_ready(client 候选)
    │  bridge_ready (client)                 │
    │ ──────────────────────────────────────>│
    │        ═══ 双方各自 Osmium_ConnectPeerP2P 打洞 ═══
    │        ═══ 成功后各自 Osmium_AuthenticateClient 验标签 ═══
    │  session_confirm                       │
    │ ──────────────────────────────────────>│  ⑩ 双方确认后会话建立
    │  session_confirm                       │
    │ <──────────────────────────────────────│
    │        ═══ 媒体流（KCP over UDP 直连） ═══
    │  session_end                           │
    │ ──────────────────────────────────────>│  任一方结束
```

说明：

- 第 ⑧⑨ 步是对称的：云端由服务器中转候选，局域网由对端直接回发
  `bridge_ready`（第 3.7 节、附录 A 第 A.7 条）。
- 媒体打洞与云端完全相同（`Osmium_ConnectPeerP2P`，最多 2 次尝试），
  只是候选里只有私网 `host` 候选、没有 `srflx`、不经过 STUN（第 8 节）。

### 5.2 步骤 ①②：建连与前置检查

1. 控制端对用户选定的 `lanIp:47800` 发起 TCP 连接，超时 5 秒。
2. 控制端生成 `sessionId`（16 字节随机数十六进制），生成 ECDH P-256 密钥对，
   发送 `connect_request`（字段见第 3.1 节；`candidates` 固定 `"[]"`，
   与云端 `SendConnectRequestAsync` 调用时传 `"[]"` 一致）。
3. 被控端按第 3.2 节顺序做前置检查；任一步失败即发送 `connect_reject`
   （`code` / `reason` 见第 9 节）并关闭 TCP 连接，不进入下一步。
4. 被控端校验 `targetDeviceId` 等于本机设备 ID；同时生成 ECDH P-256 密钥对与
   16 字节 `challengeNonce`，并按第 6.2 节预计算两个期望标签
   （临时码标签与固定码标签）。

### 5.3 步骤 ③④⑤：挑战与认证

1. 被控端发送 `connect_challenge`（第 3.3 节）。
2. 控制端校验 `enableEncryption` 与本机 `EnableEncryption` 一致，
   否则本地失败（`ENCRYPTION_MISMATCH`，不等被控端拒绝，与云端
   `P2PCoordinator.cs:1054` 行为一致）。
3. 控制端用第 6.3 节的推导算出会话 AES 密钥与 `authTag`，发送 `connect_auth`。
4. 被控端在 **15 秒**内等 `connect_auth`；超时则关闭连接（云端
   `HostSession.cs:197-208` 同为 15 秒）。
5. 被控端用 `CryptographicOperations.FixedTimeEquals` 比对收到的标签与两个预计算标签
   （临时码优先，固定码其次；第 6.2 节）；任一匹配即通过，否则回
   `connect_reject`（`INVALID_ACCESS_CODE`）并关闭 TCP 连接。
6. 通过后被控端发送 `connect_auth_verified`（附 `hostVersion`）。

### 5.4 步骤 ⑥⑦：版本检查（本地）

1. 控制端收到 `connect_auth_verified` 后发送 `session_version_report`。
2. 被控端在 **15 秒**内等该报告（云端 `HostSession.cs:247-258` 同为 15 秒）；
   超时则关闭连接。
3. 被控端本地计算兼容性（第 7 节），发送 `version_check_result`；
   若不兼容，**同时**发送 `connect_reject`（`VERSION_INCOMPATIBLE`，新码，
   见附录 A 第 A.3 条——云端被控端此时是静默返回、不发拒绝，
   局域网必须发，否则控制端只能干等超时）。
4. 控制端收到 `version_check_result` 后做与云端完全相同的三重校验
   （`P2PCoordinator.cs:1116-1125` / Dart `remote_session_controller.dart:660-665`）：
   `compatible` 为真，且 `IsVersionSupported(clientVersion)` 与
   `IsVersionSupported(hostVersion)` 均为真；任一失败即本地结束、
   并尽力补发 `session_end`（`failed:true`）。

### 5.5 步骤 ⑧⑨⑩：候选交换、打洞与确认

1. 双方各自创建媒体传输（`Osmium_CreateTransport`，STUN 参数传空/0，见第 8.1 节），
   得到本地候选 JSON。
2. 各自发送 `bridge_candidates`；收到对方的 `bridge_candidates` 后立即回发
   `bridge_ready`（携带己方候选）。等待 `bridge_ready` 的超时为 **18 秒**，
   其间每 **4 秒**重发一次己方的 `bridge_candidates`
   （与云端 `P2PCoordinator.cs:1214-1250` / Dart `remote_session_controller.dart:720-738`
   的重试逻辑完全相同）。
3. 双方各自 `Osmium_ConnectPeerP2P` 打洞（最多 2 次尝试；直连失败即失败，
   **不得**转云中继，见第 8.4 节），随后 `Osmium_AuthenticateClient` /
   `Osmium_WaitClientAuthHost` 做传输层标签校验
   （直连超时：控制端 5 秒，被控端 12 秒；与云端取值一致）。
4. 媒体认证通过后，双方各发一次 `session_confirm`；
   收到对方的 `session_confirm` 即视为会话已建立（云端由服务器下发
   `session_established` 达成同样效果，局域网无服务器，见附录 A 第 A.4 条）。
5. 被控端沿用云端的确认看门狗：发完 `session_confirm` 后 2 秒未建立则重发一次，
   15 秒仍未建立则结束会话（`"Mutual confirmation timed out"`，
   `HostSession.cs:1113-1145`）。

### 5.6 超时汇总（全部沿用云端取值）

| 等待项 | 等待方 | 超时 | 出处 |
|---|---|---|---|
| TCP 建连 | 控制端 | 5 s | 本文档新增（LAN） |
| `connect_challenge` | 控制端 | **20 s** | `P2PCoordinator.cs` / Dart `:579` |
| `connect_auth` | 被控端 | 15 s | `HostSession.cs:197` |
| `connect_auth_verified` | 控制端 | 15 s | `P2PCoordinator.cs` / Dart `:644` |
| `session_version_report` / `version_check_result` | 被控端 / 控制端 | 15 s | `HostSession.cs:247` / `P2PCoordinator.cs` / Dart `:655` |
| `bridge_ready`（其间每 4 s 重发 `bridge_candidates`） | 双方 | 18 s | `P2PCoordinator.cs` / `HostSession.cs:448` / Dart `:738` |
| WebRTC offer（如启用） | 被控端 | 18 s | `HostSession.cs:394` |
| WebRTC 通道就绪（如启用） | 被控端 | 18 s | `HostSession.cs:415` |
| 传输层标签校验 | 控制端 5 s / 被控端 12 s | — | `P2PCoordinator.cs:1575` / `HostSession.cs:429` |
| `session_confirm` 互相确认看门狗 | 被控端 | 2 s 重发，15 s 放弃 | `HostSession.cs:1113-1145` |
| 中继令牌等待 | — | 不适用 | LAN 无中继，云端的 4 s 等待不存在 |

注意：任务描述中的“15 秒级超时”是概数；**等 `connect_challenge` 的超时在
云端实现里是 20 秒，不是 15 秒**（附录 A 第 A.1 条），LAN 沿用 20 秒。

---

## 6. 认证

### 6.1 只用固定码 / 临时码

- 局域网认证**只接受两种码**：被控端当前临时码（`TemporaryAccessCode`）
  与固定码（`FixedAccessCode`，仅当 `UseFixedAccessCode` 为真）。
- **绝不走以下路径**：
  - `ltoken`（账号登录令牌）：LAN 消息禁止携带，收到即协议错误；
    云端的 `AccountAuthRequired (2010)` 刷新重试逻辑在 LAN 下不存在。
  - 同账号 secret（`SameAccountAuthSecret`）：LAN 下 `sameAccountVerified`
    恒为 `false`，该字段恒为空；不得用它代替访问码。
  - 账号登录：LAN 连接不要求任何一方登录账号；未登录也可连。
- 访问码格式：`DeviceIdentity.GenerateAccessCode` 生成，默认 6 位，
  字符集 `23456789ABCDEFGHJKLMNPQRSTUVWXYZ`（去掉易混淆的 `0/1/I/O`）。
  用户输入的码在计算前必须与云端相同地规范化：
  `Trim().ToUpperInvariant()`（见第 6.2 节）。

### 6.2 验码算法（与云端逐字节相同）

实现位置：`P2PCoordinator.ComputeAccessAuthTag`（`P2PCoordinator.cs:654-678`），
被控端比对位置：`P2PCoordinator.HostSession.cs:226-240`。
Dart 端由原生引擎 `deriveSessionMaterial` 完成同样计算
（`remote_session_controller.dart:621-638`）。

设：

- `code`：用户输入的访问码（或被控端存储的临时码/固定码）
- `sessionToken16`：`sessionId` 对应的 16 字节（`sessionId` 是其十六进制）
- `challengeNonce16`：被控端生成的 16 字节随机数（`hostChallengeNonce` 的 Base64 解码）
- `clientPub`：控制端 ECDH 公钥的 SPKI DER 字节
- `hostPub`：被控端 ECDH 公钥的 SPKI DER 字节

计算：

```
codeBytes = UTF8(code.Trim().ToUpperInvariant())
codeHash  = SHA256(codeBytes)
tag       = HMAC-SHA256(key = codeHash,
                        msg = sessionToken16 || challengeNonce16 || clientPub || hostPub)
```

- `tag` 为 32 字节，Base64 编码后放在 `connect_auth.authTag` 中传输。
- 被控端预计算两个标签：`tempTag = Tag(TemporaryAccessCode)`，
  `fixedTag = Tag(FixedAccessCode)`（仅当 `UseFixedAccessCode` 且固定码非空，
  否则以 32 字节零值占位）。
- 比对条件（必须全部满足，缺一不可）：
  1. `receivedTag.Length == 32`；
  2. `CryptographicOperations.FixedTimeEquals(receivedTag, tempTag)` 为真，
     **或**（启用固定码时）`FixedTimeEquals(receivedTag, fixedTag)` 为真。
- 必须使用 `FixedTimeEquals` 做**常量时间比较**，不得用普通 `==` /
  `SequenceEqual` 逐字节短路比较；比较前不得把标签或码写进日志
  （见第 10 节）。
- 计算用的 `codeBytes` 与 `codeHash` 在用完后必须清零
  （云端实现在 `finally` 中 `CryptographicOperations.ZeroMemory`）。

### 6.3 会话密钥推导（沿用现有推导）

实现位置：`P2PCoordinator.DeriveSessionAesKey`（`P2PCoordinator.cs:619-641`）。

```
sharedSecret = ECDH-P256(己方私钥, 对方公钥 SPKI DER)
aesKey       = HKDF-SHA256(ikm  = sharedSecret,
                           salt = sessionToken16,
                           info = ASCII("OSM1-SESSION-KEY-V1"),
                           L    = 32)
```

- 双方算出的 `aesKey` 相同；随后通过 `Osmium_SetTransportKey` 交给媒体传输。
- 音频使用独立派生：音频会话令牌为 `sessionToken16` 第 15 字节异或 `0xA5`
  （`DeriveAudioSessionToken`）；音频密钥为
  `HMAC-SHA256(key = aesKey, msg = ASCII("OSM2-AUDIO-KEY"))`
  （`DeriveAudioAesKey`）。LAN 下音频派生不变。
- 密钥材料用完后清零（云端在 `finally` 中 `ZeroMemory`，控制端在认证后
  立即清零 `aesKey` 与 `authTag`，`P2PCoordinator.cs:1588-1600`）。

### 6.4 临时码刷新策略

- 沿用现有策略：`DeviceIdentity.RefreshPolicy` 默认 `AfterEachSession`
  （`DeviceIdentity.cs:51-56`）；被控端会话结束后调用
  `SettingsService.RefreshTemporaryAccessCode()`（`SettingsService.cs:313-328`，
  调用点 `HostSession.cs:1304`）生成新码，新码保证与旧码不同（最多重试 4 次）。
- 固定码不自动刷新；无人值守场景使用固定码时，设置页必须提示使用强码
  （建议 8 位以上、混合字母数字；6 位默认码只适用于有人值守的临时分享）。
- 局域网模式不改变刷新时机：一次 LAN 会话结束后同样刷新临时码。

---

## 7. 版本检查（本地做）

### 7.1 规则

- 最低支持版本：`AppVersionInfo.MinimumSupported = "1.1.1"`
  （`src/Osmium.Core/Models/AppVersionInfo.cs:8`）。
- 判定函数：`AppVersionInfo.IsVersionSupported(raw)`（同文件 `:40-48`）：
  去空白 → 去掉前导 `v`/`V` → 取 `+`/`-` 之前的核心段 → 解析为
  `major.minor.build` → 与 `1.1.1` 比较，大于等于即支持；
  空字符串、无法解析的版本一律视为不支持。
- Dart 端等价函数：`OsmiumConstants.isVersionSupported`
  （`mobile/lib/core/constants/osmium_constants.dart:10-21`），
  同样以 `1.1.1` 为下限（`maj==1 && min==1` 时要求 `pat >= 1`）。

### 7.2 流程（本地合成 `version_check_result`）

1. 控制端在 `connect_auth_verified` 之后发送 `session_version_report`
   （`version` 字段：Windows 为 `AppVersionInfo.Current`，
   Dart 为 `OsmiumConstants.protocolVersion`，当前均为 `"1.1.2"`）。
2. 被控端收到报告后**本地**计算：

```
compatible = IsVersionSupported(clientVersion)
             && IsVersionSupported(AppVersionInfo.Current)
```

   并发送 `version_check_result`（字段见第 3.6 节）。
3. 控制端收到后做三重校验（与云端 `P2PCoordinator.cs:1116-1125` 完全相同）：
   `compatible` 为真，且 `IsVersionSupported(clientVersion)` 与
   `IsVersionSupported(hostVersion)` 均为真；任一失败即结束连接，
   提示 `"Incompatible versions: {clientVersion} vs {hostVersion}"` 或
   `version_check_result.reason` 的内容。
4. 不兼容时被控端必须**同时**发送 `connect_reject`（`VERSION_INCOMPATIBLE`），
   因为云端被控端在版本不兼容时是静默返回、不发拒绝的（附录 A 第 A.3 条），
   局域网若照搬，控制端会等到 15 秒超时才知道失败。

### 7.3 注意事项

- 版本检查只比较“是否 ≥ 1.1.1”，不要求两端版本号完全相等；
  `1.1.2` 与 `1.1.1` 可以互连，`1.1.0` 及以下拒绝。
- `connect_auth_verified.hostVersion` 字段**不作为**版本检查的依据
  （现有解析器根本不读它，见附录 A 第 A.2 条）；唯一依据是
  `version_check_result` 中的两个版本字段。

---

## 8. 候选交换与媒体

### 8.1 传输创建：STUN 跳过

- 云端创建媒体传输：`Osmium_CreateTransport(stunHost, stunPort, ...)`，
  其中 `stunHost`/`stunPort` 来自 `GetStunEndpoint()`，默认取信令服务器的
  host 与 `AdvertisedStunPort`（`P2PCoordinator.cs:606-617`）。
- 局域网模式：**不传 STUN 地址**，调用时 `stunHost = null`、`stunPort = 0`
  （与云端 `RelayOnly` 模式下 `GetStunEndpoint` 返回 `(null, 0)` 的做法一致，
  见 `HostSession.cs:188-190`）；传输只绑定本地 UDP 端口、只产生 `host` 候选。
- **实测发现的原生层 bug（2026-12-04，已修）**：旧版 `Osmium_CreateTransport`
  在 `stunHost == null && stunPort == 0` 时直接返回 `candidates = "[]"`，
  根本不绑 socket、不枚举本机地址。后果是双方 `bridge_candidates` 都是 `"[]"`，
  控制端 `skipDirectVideo` 为真、打洞整个跳过，进而 fallback 云端中继失败
  （局域网无 relay token，报错“云端中继连接失败”）。
  修复：删掉该特判，任何情况下都走 `InitializeAndProbeStun`；
  该函数在无 STUN 时只绑 socket、枚举本机网卡产出 `lan4`（tier 1）与
  `loopback` 候选，跳过全部 STUN 探测（包括三个 fallback STUN，不做 DNS、不发包、
  不等待）；有 STUN 时（云端路径）行为与原来完全一致。
  `ConnectPeer` 不用改：它对所有 tier 的候选从 t=0 就一起打洞，`lan4` 候选
  会被优先尝试。
- `EnableEncryption` 与云端一致：默认 `true`（`OsmiumSettings.cs:149-153`）；
  双方不一致即 `ENCRYPTION_MISMATCH`，不得在 LAN 下放宽。

### 8.2 候选过滤

- `Osmium_CreateTransport` 返回的候选 JSON 数组原样用于 `bridge_candidates`，
  但局域网发送前必须过滤：**只保留 `type == "host"` 且 IP 为私网地址的候选**；
  `srflx`（服务器反射）候选在 LAN 下不会产生，万一出现必须去掉
  （云端代码以 `localCandidatesJson.Contains("\"srflx\"")` 判断是否拿到反射候选，
  `P2PCoordinator.cs:1131`；LAN 下该检查恒为假）。
- 音频传输（`audioCandidates`）同样处理；无音频传输时填 `"[]"`。
- 候选中的 IP 必须是第 10 节定义的私网地址；出现公网 IP 的候选一律丢弃。

### 8.3 打洞与媒体

- 双方用 `Osmium_ConnectPeerP2P(transport, sessionToken, 1, 对方候选 JSON, 1400, ...)`
  直连（云端 `P2PCoordinator.cs:1417-1445`），最多尝试 2 次。
- 媒体加密：打洞成功后 `Osmium_SetTransportEncryption(transport, 1/0)` +
  `Osmium_SetTransportKey(transport, aesKey)`，与云端一致；
  KCP 开关：`Osmium_SetTransportKcpEnabled(transport, bridge.KcpEnabled ? 1 : 0)`。
- **优先 KCP 直连**：`transportCaps` 固定含 `"kcp-v1"`；只要对端 `bridge_ready`
  的 `kcpEnabled` 为真即启用 KCP，不强制 WebRTC。

### 8.4 失败即失败：没有中继

- 云端直连失败时走 `SwitchToCloudRelayAsync()`（`relay_fallback` +
  `CloudRelayTransport`，路由值 `transportRoute = 4`）。
- **局域网模式禁止该路径**：直连失败（`punchOk == 0` 且 2 次尝试用完）
  即返回失败，不得发送 `relay_fallback`，不得连接任何中继；
  控制端提示“局域网直连失败”，被控端释放会话位。
- 鉴权阶段同样禁止中继重试：视频鉴权失败后局域网下不再切中继重验，
  直接按鉴权失败返回。
- 局域网直连失败的提示文案为 `Lan_DirectFailed`：
  “局域网直连失败：双方没能建立直连通道，请检查 Windows 防火墙是否放行
  Osmium 的 UDP 流量”——媒体 UDP 走原生传输绑的临时端口，安装包目前没有
  放行防火墙的规则（`Osmium.Installer/`、`scripts/`、`.github/workflows/`
  中无 `firewall`/`netsh` 相关内容，2026-12-04 核实），防火墙默认拦入站
  UDP 时打洞仍可能被拦，实测前须手动放行。
- 同理，音频直连失败时 LAN 下不发 `relay_fallback`（`channel="audio"`），
  音频失败不影响视频（云端已有“音频失败视频不受影响”的隔离逻辑，
  `P2PCoordinator.cs:1260` 注释）。

### 8.5 WebRTC：不强制

- `connect_challenge.webrtcSupported` 与 `incoming_connect.webrtcRequested`
  字段保留；默认双方都按 `false` 处理，走 KCP 直连。
- 若未来双方协商启用 WebRTC，沿用现有 `webrtc_offer` / `webrtc_answer` /
  `webrtc_ice` 消息与 `WebRtcPeerTransport` 流程，STUN 参数传空；
  本文档不定义新的 WebRTC 信令。
- 云端 `RelayOnly` 模式明确拒绝 WebRTC 客户端
  （`HostSession.cs:324-330`，`TRANSPORT_ERROR`）；LAN 下无此限制，
  但是否启用由双方能力决定，不做强制要求。

---

## 9. 错误码与会话结束

### 9.1 复用现有 `connect_reject` 语义

`connect_reject` 字段：`sessionId` / `targetClientDeviceId` / `code` / `reason`
（发送方 `SignalingClient.SendConnectRejectAsync`，`SignalingClient.cs:1311-1323`；
解析时 `cooldownMs` 从 `remainingMs` 或 `cooldownMs` 字段读取，
`SignalingClient.Protocol.cs:800-819`）。

| `code` | 含义 | 由谁在何时发出 | 云端出处 |
|---|---|---|---|
| `REMOTE_DISABLED` | 被控端关闭了远程控制 | 被控端，前置检查 | `HostSession.cs:25, 62, 988` |
| `HOST_BUSY` | 已有活跃被控会话 | 被控端，前置检查 | `HostSession.cs:32` |
| `USER_DECLINED` | 被控端用户拒绝了连接确认 | 被控端，前置检查（`RequireApprovalDialog` 为真时） | `HostSession.cs:55` |
| `ENCRYPTION_MISMATCH` | 双方加密开关不一致 | 被控端前置检查；控制端收到 `connect_challenge` 后也可本地判定 | `HostSession.cs:41`；`P2PCoordinator.cs:1054` |
| `BAD_TOKEN` | `sessionId` 非法（非 16 字节）或目标设备 ID 与本机不符 | 被控端，前置检查 | `HostSession.cs:71` |
| `INVALID_ACCESS_CODE` | 访问码错误（标签比对失败，或 `authTag` 不是合法 Base64 / 长度非 32 字节） | 被控端，验码失败；控制端媒体层验签失败时也本地报同义错误 | `HostSession.cs:226, 237, 434, 803` |
| `TRANSPORT_ERROR` | 被控端绑定 UDP 套接字失败 / 初始化 WebRTC 失败 | 被控端，传输创建失败时 | `HostSession.cs:309, 319, 353, 391` |
| `VERSION_INCOMPATIBLE` | **LAN 新增**：版本不兼容 | 被控端，随 `version_check_result(compatible=false)` 一并发出 | 云端无此码（附录 A 第 A.3 条） |

云端数字错误码（如 `AccountAuthRequired 2010`、`CaptchaRequired`、`DeviceOffline`、
`ConnectCooldown`、`RateLimited` 等，见 `P2PCoordinator.cs:903-935` 的 `FormatReject`）
**全部是服务器行为，局域网不存在**，不得在 LAN 下发送或处理。

### 9.2 局域网特有的失败（控制端本地错误，不经过 `connect_reject`）

| 情况 | 控制端提示 | 备注 |
|---|---|---|
| 对端不可达 | TCP 建连 5 秒超时 / 连接被拒 | 目标可能关机、未开 LAN 模式、防火墙拦截；不得自动改走云端 |
| 握手超时 | 按阶段提示（等待挑战/验证/版本/桥接超时） | 超时取值见第 5.6 节 |
| 版本不兼容 | `"Incompatible versions: {client} vs {host}"` | 依据 `version_check_result`（第 7 节） |
| 直连失败 | `"Failed to establish connection (direct …)"` | 2 次打洞失败且无中继可转（第 8.4 节） |
| 对端关闭连接 | 握手任一阶段 TCP 断开 | 按“连接中断”处理 |
| 目标 ID 不符 | `BAD_TOKEN` | 被控端校验 `targetDeviceId` 失败时发出 |

### 9.3 会话结束

- 正常结束：任一方发送 `session_end`（`reason` 说明原因，`failed:false`），
  对方收到后停止媒体、释放会话位、关闭 TCP 连接；收到方不需回 `session_end`。
- 异常结束：发送 `session_end`（`failed:true`）；控制端在 `bridge_ready` 之后
  的任何失败都必须发 `failed:true` 的 `session_end`，否则被控端会话位不释放
  （第 3.8 节）。
- 被控端会话结束后刷新临时码（第 6.4 节），然后才接受下一个 `connect_request`。
- `session_end` 解析：`reason` 缺失时默认为 `"Peer ended session"`；
  `peerOffline` 字段为云端专有，LAN 下不发送（`SignalingClient.Protocol.cs:832-872`）。

---

## 10. 安全边界

1. **只接受私网来源**：
   - 被控端 TCP 47800 可绑定 `0.0.0.0`，但接受连接后必须检查对端 IP；
     仅接受 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16` 与链路本地
     `169.254.0.0/16`（IPv6 时为 `fe80::/10`）；其余来源直接关闭连接，
     不发任何消息。
   - 同理，控制端只向私网地址发起连接；用户手动输入公网 IP 时直接拒绝，
     不发起建连。
   - 发现信标的 `lanIp` 与候选中的 IP 同样只接受私网地址。
2. **认证失败限速 / 冷却**：
   - 被控端按来源 IP 计数：5 分钟内累计 5 次 `INVALID_ACCESS_CODE` 后，
     对该 IP 冷却 60 秒（期间直接关闭连接、不回 `connect_reject` 的具体原因、
     不消耗新的挑战随机数）。
   - 单个会话只允许一次 `connect_auth` 尝试；失败即关闭 TCP 连接，
     重试必须重新建连、重新走完整握手（新的 `sessionId` 与 `challengeNonce`）。
   - 控制端不得无限制自动重试；用户手动重试时，前一次失败的连接必须已完全关闭。
   - 云端的服务器侧冷却（`ConnectCooldown` 数字码、`remainingMs`）在 LAN 下不存在，
     由被控端本地执行上述限速。
3. **访问码不在日志里明文记录**：
   - 现有实现已做到：验码失败只记 `"Rejected incoming connection from {deviceId}: invalid access code"`
     （`HostSession.cs:231`），不记码本身；LAN 实现必须保持，
     也不得记录 `authTag`、`challengeNonce`、会话 AES 密钥、信标以外的任何密钥材料。
   - `sessionId` 可以记（它是随机令牌、不是码），但不得与访问码关联记录。
4. **防火墙**：
   - 被控端需放行 **TCP 47800 入站**与 **UDP 47801 入站**（监听广播）；
     控制端需放行 UDP 47801 入站（收信标）与 TCP 47800 出站。
   - 首次启用局域网模式时，Windows 端应触发系统防火墙放行提示；
     用户拒绝放行时，明确提示“局域网直连不可用”，不得静默失败。
5. **其他**：
   - 局域网信令不做 TLS：安全完全依赖第 6 节的 HMAC 认证与 ECDH 会话密钥；
     不得在局域网内传输明文访问码（只传 `authTag`）。
   - 发现信标不含任何密钥材料；同一局域网内的其他设备能看到设备名与 IP，
     这是发现功能的固有可见性，应在设置页说明。

---

## 附录 A：与任务描述不符 / 实现时必须注意的事实

以下均在基线提交 `9a80da0` 上逐行核实过；实现时不得按“想当然”处理。

### A.1 等 `connect_challenge` 的超时是 20 秒，不是 15 秒

- Windows：`P2PCoordinator.cs` 等 challenge 用 `CancelAfter(TimeSpan.FromSeconds(20))`；
  Dart：`remote_session_controller.dart:579` 同为 `Duration(seconds: 20)`。
- 其余阶段确为 15 秒（auth、version），`bridge_ready` 为 18 秒（4 秒重试）。
  本文档第 5.6 节按实际值书写。

### A.2 `connect_auth_verified.hostVersion` 发了但没人读

- 发送方 `SendConnectAuthVerifiedAsync(sessionId, targetClientDeviceId, hostVersion)`
  确实带了 `hostVersion`（`SignalingClient.cs:1238-1248`）。
- 但接收解析（`SignalingClient.Protocol.cs:577-586`）只读 `sessionId` 与
  `hostDeviceId`；`ConnectAuthVerifiedEventArgs`（`SignalingClient.cs:254-267`）
  也没有 `HostVersion` 字段。
- 结论：版本信息不得依赖该字段；LAN 的版本交换以
  `session_version_report` + `version_check_result` 为准（第 7 节）。

### A.3 没有版本不兼容的 `connect_reject` 码；云端被控端是静默拒绝

- 全仓库检索 `VERSION_INCOMPATIBLE` / `VersionIncompatible`：零命中。
- 云端被控端版本不兼容时（`HostSession.cs:260-270`）只是记日志并 `return`，
  不发 `connect_reject`；控制端靠 `version_check_result.compatible == false`
  本地结束。
- LAN 必须新增 `VERSION_INCOMPATIBLE` 码并随 `version_check_result` 一并发出
  （第 7.2 节第 3 步），否则控制端在“被控端已走、控制端还在等”的情况下
  只能干等 15 秒超时。

### A.4 没有入方向 `session_confirm` 的处理；云端靠服务器下发 `session_established`

- `SignalingClient.Protocol.cs` 与 Dart `signaling_client.dart` 均无
  `case "session_confirm"`；双方只“发”不“收”。
- 云端互相确认的机制是：双方把 `session_confirm` 发给服务器，
  服务器下发 `session_established`（`sessionId` / `startedAt` /
  `clientDeviceId` / `hostDeviceId`），双方据此置位
  （`P2PCoordinator.cs:1253-1325`，`OnSignalingSessionEstablished`）。
- LAN 必须二选一（实现时定夺，本文档推荐前者）：
  （a）新增入方向 `session_confirm` 处理，收到对方的即视为已建立；
  （b）在本地合成 `session_established` 事件。
  无论选哪种，被控端的 2 秒重发 / 15 秒放弃看门狗（第 5.5 节第 5 步）保留。

### A.5 发送字段 ≠ 接收字段：云端靠服务器改写，LAN 发送方必须直接发解析器要的字段

| 消息 | 云端发送方发出的字段 | 云端接收方解析器要的字段 | LAN 发送方必须发 |
|---|---|---|---|
| `connect_request` | `targetDeviceId` | `clientDeviceId`（`GetProperty` 必填） | `targetDeviceId` **+** `clientDeviceId`（新增） |
| `connect_challenge` | `targetClientDeviceId` | `hostDeviceId`（`GetProperty` 必填） | `hostDeviceId`（新增） |
| `connect_auth` | `targetDeviceId` | `clientDeviceId`（`GetProperty` 必填） | `clientDeviceId`（新增） |
| `connect_auth_verified` | `targetClientDeviceId` | `hostDeviceId`（`GetProperty` 必填） | `hostDeviceId`（新增） |
| `session_end` | `targetDeviceId` | `fromDeviceId`（可选，缺失为空） | `targetDeviceId` 不变；接收方应以 TCP 对端身份补 `fromDeviceId` |

### A.6 `version_check_result` 与 `bridge_ready` 在云端都由服务器合成，LAN 必须本地合成

- `version_check_result`：云端由服务器在收到双方 `session_version_report` 后合成；
  LAN 由被控端在收到控制端报告后本地合成（字段不变，见第 3.6 节）。
- `bridge_ready`：云端由服务器把一方的 `bridge_candidates` 转给另一方；
  LAN 由收到 `bridge_candidates` 的一方本地合成并回发己方候选
  （字段不变，`relay*` 留空，见第 3.7 节）。
- 这两处是 LAN 实现中仅有的两处“角色扮演服务器”的逻辑，应集中在一个
  `LanSignalingPeer`（或同等）组件内，不得散落在 `P2PCoordinator` 各处。

### A.7 发现：仓库里没有任何局域网发现或监听端口

- 全仓库检索 `UdpClient` / 广播监听：仅 `WakeOnLanService.cs` 用
  `UdpClient` 发 WoL  magic packet（按网卡枚举子网广播地址，可作第 4.3 节的
  实现先例），没有任何 UDP 监听、没有任何发现协议。
- 连接页目前只能输设备 ID（任务背景已确认）；发现列表、UDP 47801 监听、
  信标发送均为新增。

### A.8 Dart 上报的版本与 Windows 不是同一个来源

- Windows `session_version_report` 发 `AppVersionInfo.Current`
  （程序集版本，缺省回退 `"1.1.2"`）。
- Dart `sendVersionReport` 发 `OsmiumConstants.protocolVersion`（常量 `"1.1.2"`，
  `mobile/lib/core/constants/osmium_constants.dart:6`）。
- 当前值相同，判定结果一致；但两者是两个来源，改版号时必须同步改，
  否则跨端版本检查会出现一方报新、一方报旧。

### A.9 任务背景中“bridge_candidates / bridge_ready 之后媒体才直连”的表述需精确化

- 实际顺序是：`connect_request` 本身已带 `candidates` 字段，
  但控制端发请求时固定传 `"[]"`（`P2PCoordinator.cs:913` 与 Dart `:847`），
  真实候选只在版本检查通过后由 `bridge_candidates` 交换；
  `bridge_ready` 是服务器（LAN 下是对端）回发的对方候选，
  双方拿到 `bridge_ready` 后才 `Osmium_ConnectPeerP2P` 打洞。
- 本文档第 5.1 节时序图按此实际顺序书写。

### A.10 端口无冲突已核实

- 在基线提交上检索 `47800` / `47801`：零命中；`SignalingServerOverride`
  与端口无关。TCP 47800 / UDP 47801 可直接使用。

---

## 附录 B：实现检查清单（非协议，开发时对照）

- [ ] 新增 `LanSignalingPeer`（或同等）：TCP 47800 监听 + 行分隔 JSON 收发 +
      本地合成 `version_check_result` / `bridge_ready`（A.6）。
- [ ] 新增入方向 `session_confirm` 处理（A.4），或本地合成 `session_established`。
- [ ] `connect_request` / `connect_challenge` / `connect_auth` /
      `connect_auth_verified` 补发解析器必填的设备 ID 字段（A.5）。
- [ ] 新增 `VERSION_INCOMPATIBLE` 拒绝码（A.3）。
- [ ] 解析 `connect_auth_verified.hostVersion`（可选；A.2），或明确不解析。
- [ ] 发现：UDP 47801 信标发送（3 s 间隔）与监听（9 s 过期），手动 `IP:端口` 输入。
- [ ] 私网来源检查（第 10 节第 1 条）与认证失败限速（第 10 节第 2 条）。
- [ ] `Osmium_CreateTransport(null, 0)` 调用路径与候选私网过滤（第 8.1–8.2 节）。
- [ ] 禁用 LAN 下的 `relay_fallback` / `ltoken` / 同账号路径（第 3.9、6.1、8.4 节）。
- [ ] 日志不含访问码与密钥材料（第 10 节第 3 条）。
- [ ] 设置项（建议名，非既有字段）：`LanDirectEnabled`、`LanDiscoveryEnabled`、
      `LanTcpPort = 47800`、`LanDiscoveryPort = 47801`；与既有的
      `SignalingServerOverride`（自建云端信令）互不干扰。
- [ ] 防火墙放行提示（TCP 47800 入站 + UDP 47801）。
