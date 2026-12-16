# 手机和电脑之间的协议 v2

`pc/mobile`、`ios/WifeLink` 和 `android/app/src/main/java/io/wife/mobile/link` 共享配对、会话与封包规则。`pc/tests/vectors.json` 是三端的字节对照，业务消息新增字段不改变密码算法、帧头或测试向量。

## 宿主边界

电脑桥以 `wife-mobile` 身份通过 AddonSDKWife 连接纯 Rust WifeBody 的 `ws://127.0.0.1:18765/v1/addon`。手机只连接电脑，身份和记忆由宿主管理，Qwen4 在电脑侧生成回复。手机不接收模型或提示词。没有第三方 STUN、中转或推送，公共 DHT 仅用于可选地址发现。

| 场景 | 桥与宿主之间的交互 |
|---|---|
| 在场 | `health` 同步 `name`、`character`、`awake`、`mobile_sleep`、`sensory_gates`。`subscribe` 更新上下文、音频归属和通话设备，`presence` 指示离席。 |
| 头像 | `health.avatar_id` 非空时，桥向 `avatar` 请求同 ID 的标准 Base64 JPEG，转为 WifeLink 的 b64。当前宿主未提供 ID 时，桥按角色选用电脑端设置的备用 JPEG。 |
| 聊天 | `stt` 上传 16 kHz 单声道 WAV，`speaker=phone`。`see` 上传 JPEG，照片描述放入 `input.seen`。`input` 使用消息 ID 并等待回复，按需用 `tts` 取 WAV。 |
| 实时语音 | `send_uplink_audio` 连续发送同一流号的 PCM16，空块结束。下行 `binary.start`、音频块和 `binary.end` 交由 SDK 分派，播放进度与结果回报 `audio-result`。 |
| 耳机与哄睡 | `mobile.relay` 申请、续租和释放播放路径，`mobile.sleep` 设置或查询哄睡。`relay.script` 按流号匹配定位。 |
| 声纹 | `voiceprint` 的 `action=count/add/clear` 分别查询、录入和清空。仅 `add` 附带 WAV。桥只使用宿主返回的 `count`，出错保留原计数并回传错误。 |

## 记号

- `hk(ikm, info, n=32)`：HKDF-SHA256，salt 固定 `b"wife-mobile/1"`，`info` 是字节串。
- `seal(key, obj, aad)`：`nonce(12 字节随机) ‖ ChaCha20-Poly1305(key, nonce, utf8(json(obj)), aad)`；`open` 反过来。JSON 不带空格。
- `b64`：base64url，不补 `=`。`ms`：Unix 毫秒。
- 握手消息都带 `t`（ms）和 `id`（随机 8 字节的 b64）；收方丢掉和自己时钟差 5 分钟以上的、以及见过的 `id`。
- 地址写成 `"1.2.3.4:5"` 或 `"[2001:db8::1]:5"`。

## 端口

电脑一个 IPv4 和一个 IPv6 UDP 端口，都是 18766；手机各一个，由系统分配。配对、握手、会话（以及选了 BT 网络时的 DHT）都在上面。包靠开头区分：`d` 是 DHT（bencode 字典），`WP1` 配对，`WM1` 握手，`WC` 会话。

## 配对（扫码一次，阅后即焚）

1. 电脑每次“配对新手机”生成一次性的配对秘密 `S`（32 字节）和一对临时 X25519 密钥 `pc`。它们只在内存里：5 分钟后、窗口关掉或配对成功就丢掉，不写盘，不能再显示；要再配就生成新的。
2. 二维码：`wife://pair?v=1&pc=<b64(pc_pub)>&s=<b64(S)>&n=<电脑名，URL 编码>&l=<ip:port,ip:port>`（`l`：电脑的局域网 IPv4 地址和端口）。
3. 手机生成临时 X25519 密钥 `ph`，算出链路密钥 `K = hk(X25519(ph_priv, pc_pub) ‖ S, b"link" ‖ pc_pub ‖ ph_pub)`。只拍到二维码的人没有两边的私钥，算不出 `K`。
4. 手机把请求发到 `l` 的每个地址和 `255.255.255.255:18766`（iPhone 没有广播权限，只发 `l`）：
   `b"WP1" ‖ ph_pub ‖ seal(hk(S, b"pair"), {"name", "t", "id"}, aad=b"WP1" ‖ ph_pub)`。
5. 电脑用当前的 `S` 打开，算出同一个 `K`，给这台手机分 8 字节的设备号 `dev`，存下 `{dev, name, K}`（`K` 用 Windows DPAPI 加密存盘），丢掉 `S`，回：
   `b"WP1" ‖ ph_pub ‖ seal(K, {"type":"paired","dev":b64(dev), …here 的字段…}, aad=b"WP1" ‖ ph_pub)`。
6. 手机确认 `K` 一致，把 `K`、`dev` 和 `here` 的内容存进系统加密的地方（安卓 Keystore、iPhone 钥匙串），丢掉 `ph_priv`。手机上没有任何地方能把 `K` 显示出来。

电脑端“忘记这台手机”就删掉它的 `K`，这台手机再也连不上，要重新扫码。

## 握手

装在 `b"WM1" ‖ dev ‖ seal(K, msg, aad=b"WM1" ‖ dev)` 里，电脑从收到的地址原路回。

| 消息 | 方向 | 内容 |
|---|---|---|
| `where` | 手机→电脑 | 在家时问电脑在哪：App 打开、回到前台、连上 WiFi 时发到上次的局域网地址和广播 |
| `here` | 电脑→手机 | `{"name","find","lan":[…],"away":[…],"nodes":[…]}`。`find` 是外出方式（`mail` / `ipv6` / `dht` / `pair`）；`lan` 局域网地址；`away` 外出时拨的地址（IPv6 全球地址、手填的公网 IPv4 映射；选 `dht` 时还有 DHT 看到的公网 IPv4）；`nodes` 好用的 DHT 节点（只在 `dht` 时有） |
| `offer` | 手机→电脑 | `{"sid":b64(4 字节),"e":b64(手机临时 X25519 公钥),"ping":秒}`，`ping` 见“会话” |
| `answer` | 电脑→手机 | `{"sid","re":offer 的 id,"e":b64(电脑临时公钥)}` |

拨号：在家把 `offer` 发到局域网地址和广播，外出发到 `away` 的每个地址，每 500 ms 重发一次，最多 5 秒；谁先回 `answer` 就用谁。同一台手机拨来新的会话，电脑就关掉它的旧会话。

## 近处直连与热点防电脑偷跑流量

同一 Wi-Fi 自动直连，插 USB 数据线直连 iPhone 可传无损音频、延迟最低。使用个人热点时建议开启电脑的「防电脑通过手机热点偷跑流量」。Windows 只处理 BT PAN 和 USB 个人热点（`Apple Mobile Device Ethernet`），不改普通 Wi-Fi。IPv4 和 IPv6 都设置 `IgnoreDefaultRoutes Enabled`、`RouterDiscovery Disabled`、`InterfaceMetric 9999`，移除网卡上的 `0.0.0.0/0` 和 `::/0`，保留直连手机的路由。桥每 30 秒检查，具备管理员权限时按已保存偏好修复，切换后立即复查。会话 `state.bt_pan_protected` 由电脑报告，未知时省略。手机不按蜂窝或低数据模式停发画面。

## 外出时电脑地址变了

| `find` | 怎么办 | 经过第三方 |
|---|---|---|
| `mail` | iPhone 旧地址拨不通时查一次自己的加密草稿，再直拨 | 邮箱仅保存密文和主题等元数据 |
| `ipv6` | 地址在配对时、每次在家收到 `here`、会话中电脑地址变了时（会话消息 `here`）更新；外出时也可手动导入地址 | 不经过 |
| `dht` | 同上；另外拨不通时去 BT 的 DHT 查一次电脑最新的 `here`，再拨 | 只在找不到时经过 DHT 节点 |
| `pair` | 外出地址沿用配对或上次手动导入值，局域网地址继续更新 | 不经过 |

四种外出直连都要家里电脑能被直接连到：IPv6 防火墙（光猫或路由器）放行 UDP 18766，或者公网 IPv4 加端口映射；电脑的 Windows 防火墙也要放行。

### 自有邮箱草稿与加密地址暗号

两种暗号都按每部手机自己的 `K` 和原始 8 字节 `dev` 生成，沿用上文的 `seal`、无填充 URL 安全 `b64`。明文 `here` 只含 `name`、`find`、`lan`、`away`、`t`（Unix 毫秒）。没有 `nodes`、`type`、`id` 或密钥。暗号可离线保存，不适用握手的五分钟窗口。三端固定向量见 `pc/tests/vectors.json` 的 `beacon`。

- 邮箱用 `payload = seal(K, here, aad = b"wife-mail/1" || dev)`，主题 `[WifeLink] <b64(dev)>`，纯文本正文 `WME1:<b64(dev)>:<b64(payload)>`。
- 手动更新用 `payload = seal(K, here, aad = b"wife-here/1" || dev)`，文本和二维码内容都是 `wife://here?v=1&d=<b64(dev)>&p=<b64(payload)>`。

电脑选 `find="mail"` 后，首次发布、配对设备或公网 `away` 变化、每 6 小时心跳及手动测试时写入。平时不轮询邮箱，失败 5 分钟后重试。TLS IMAP 默认 993，用应用专用密码 `LOGIN`。`LIST` 优先找 `\Drafts` 标志，其次 `Drafts` 或 `[Gmail]/Drafts`，否则回退 `INBOX` 并提示。先查同主题旧 UID，再 `APPEND` 新的已读草稿。仅对主题完全相同且能验真的旧暗号标记 `\Deleted`，有 UIDPLUS 时 `UID EXPUNGE` 定向清理，否则交给服务器清理，不清空其他已删除邮件。不使用 SMTP 或推送。

电脑配置以 DPAPI 密文落盘。iPhone 加密会话 `hello.need_mail` 表示是否请求首次配置。电脑只向声明该字段的在线配对设备发送 `{"type":"mail_cfg","host":…,"port":993,"user":…,"password":…,"force":false}`。手动同步时 `force=true`。iPhone 仅存入本机 Keychain，清除后不再自动请求。

iPhone 本轮拨号 5 秒无应答且已配置邮箱时，执行 `LOGIN → LIST → EXAMINE → SEARCH UNDELETED SUBJECT → FETCH BODY[TEXT] → LOGOUT`，优先取最新有效暗号。按字节读 IMAP literal，校验设备、用途和认证标签后更新地址，立即重拨。重试不会持续访问邮箱。

任一种寻址方式都可通过私密邮件、备忘录或私聊传给自己一行地址暗号或二维码。iPhone 粘贴或扫码，Android 扫码。无需重配，不覆盖 `K`。邮箱能看到登录来源与主题，正文不暴露设备名或 IP。确认新地址后，声音、消息和画面全程端到端直连，零第三方中转。

### `dht`：BT 的 DHT（BEP 5、42、43、44），只在找不到时用

- **电脑**：地址变了时，把 `here`（不带 `nodes`）发布成一条 DHT 条目；条目约 2 小时过期，所以每小时补发一次。电脑在线时也回应别人的查询（ping、find_node、get_peers、announce_peer、get、put），节点号按 BEP 42 由公网 IP 算出，用了别人的也还一点。
- **手机**：只在拨不通时查一次，查询里标 `"ro":1`（BEP 43 只读节点），不替别人存东西，别人也不会来问它。
- **加入**：电脑存下遇到的节点，启动时从这些节点开始，一个都不回话时（第一次运行、或关机很久）才问 BT 的公共引导节点（`router.bittorrent.com:6881`、`dht.transmissionbt.com:6881`、`dht.libtorrent.org:25401`）。手机从不问引导节点，只用电脑在 `here` 里给的、以及自己查询中遇到的节点。
- **电脑自己的公网 IPv4**：DHT 回包里的 `ip`（BEP 42）就是对方看到的地址，取最近几次多数一致的那个，放进 `away`。只有路由器上做了端口映射或 NAT 足够宽松时，手机才拨得进来。
- **钥匙**：按天从 `K` 派生 Ed25519 钥匙：`day = floor(unix 秒 / 86400)`，`seed = hk(K, b"dht" ‖ day 的 4 字节大端)`，种子即私钥。没有 `K` 就算不出公钥、找不到也认不出这条目，每天一换；读的时候今天和昨天的都试。
- **条目**（BEP 44 可变条目）：salt `b"pc"`，目标 `sha1(公钥 ‖ salt)`，值 `seal(K, here, aad=b"pc")`（不超过 1000 字节），`seq` 用写入时的 ms。

## 会话

手机和电脑之间一条加密的会话，聊天、语音、照片都在上面；打电话时上面多走实时声音。

| 手机 | 什么时候开会话 | `ping` |
|---|---|---|
| 安卓 | 常驻服务一直开着一条（开机自启，通知栏有一条“和她连着”）；App 在前台时把节奏改快 | 45，前台 5 |
| iPhone | App 在前台时；设置里开着“后台保持连接”（默认开）时切到后台也一直开着（后台一直放没有声音的音频，iOS 才不停下 App）；关着时，iOS 的后台刷新把 App 叫醒时开一会儿，取完电脑存着的消息就挂断 | 45，前台 5 |

### 密钥

`ks = hk(X25519(自己的临时私钥, 对方临时公钥) ‖ K, b"call" ‖ sid ‖ e_手机 ‖ e_电脑, 64)`，前 32 字节手机→电脑，后 32 字节电脑→手机。握手用 `K` 认证，临时密钥用完即丢：以后就算 `K` 泄露，录下的会话也解不开（前向保密）。

### 包

`b"WC" ‖ sid(4) ‖ n(8，大端，每个方向从 1 递增) ‖ ChaCha20-Poly1305(方向密钥, nonce = 4 个 0 字节 ‖ n, 明文, aad = 前 14 字节)`

收方用 64 个包的窗口防重放，并且总是回给最近一个合法包的来源地址（手机换了网络，电脑跟着换）。明文第一个字节是种类：

| 种类 | 内容 |
|---|---|
| `0x01` ping | 8 字节 ms，对方原样回 `0x02` pong。两边每 `ping` 秒 ping 一次，保持手机那边的 NAT 映射；`4 × ping` 秒（至少 20 秒）收不到合法的包算断线 |
| `0x03` 声音 | 2 字节序号 ‖ 一帧 20 ms 的 Opus，通话双向，哄睡只从电脑发往手机 |
| `0x04` 消息 | 4 字节序号 ‖ 1 字节（`0` 最后一片，`1` 后面还有）‖ 最多 1000 字节的 JSON 片段。长消息拆成几片，各占一个序号；同时最多 32 片没确认，其余排队；按序拼回交付，300 ms 没确认就重发。PC 接收重组上限 8 MiB，发送还需遵守对端的接收上限 |
| `0x05` 确认 | 4 字节：已按序收到的最大消息序号 |
| `0x06` 挂断 | 无 |
| `0x07` 中转 | 实时音频记录，不重传 |

声音的编码：

- 他的声音（通话的麦克风、语音消息、录声纹）：16 kHz 单声道，Opus 语音模式 24 kbps，20 ms 一帧。手机用系统的回声消除和降噪。
- 她的声音：48 kHz，20 ms 一帧。手机在 `hello` 里声明 `sleep: true`，通话和哄睡时接收双声道 Opus（64 kbps）。手机先缓冲约 80 ms，丢的帧交给解码器补。
- 消息里的一段录音（`opus` 字段）：依次的 `2 字节大端长度 ‖ 一帧`，整段 b64。

### 消息（JSON）

聊天的每一条带 `id`（发的那边起的随机 8 字节 b64）和 `t`（ms）。

| 方向 | 消息 |
|---|---|
| 手机→电脑 | `{"type":"hello","app","avatar_id","voice_replies","device_state","sleep"}` 会话开始和切换时：`open` App 在前台、`standby` 后台保持连接、`fetch` 后台刷新来取消息。可选的 `avatar_id` 是手机已缓存的头像 ID；`voice_replies:true` 希望她在电脑上说的话也附语音，默认关闭 |
| 手机→电脑 | `{"type":"prefs","voice_replies","device_state"}` 更新语音偏好和手机设备状态授权。自动播放只保存在手机上 |
| 手机→电脑 | `{"type":"state","avatar_id"}` 主动刷新宿主状态，携带已解码的头像 ID。连接、`hello` 和聊天上行也会刷新 `health`。 |
| 手机→电脑 | `{"type":"bt-pan","on":true}` 请求电脑切换热点保护，最终状态以电脑复查的 `state.bt_pan_protected` 为准。 |
| 手机→电脑 | `{"type":"relay-retry"}` 用户手动重开中转。采集失败后暂停所有线路的采集，直到手动重开或更换播放设备。 |
| 手机→电脑 | `{"type":"pace","ping"}` 改 ping 的节奏 |
| 手机→电脑 | `{"type":"say","id","t","text","voice"}` 打字给她；`voice=true`：要她也用她的声音回（手机上开了“她总是用语音回”），可以没有 |
| 手机→电脑 | `{"type":"voice","id","t","ms","opus"}` 他的一段语音 |
| 手机→电脑 | `{"type":"photo","id","t","jpeg","text","voice"}` 一张照片（b64 的 JPEG，长边不超过 1600 像素），`text`、`voice` 可以没有 |
| 手机→电脑 | `{"type":"call","on":true,"near"}` 开始通话；`{"type":"call","on":false}` 结束。`near=false` 时电脑给她的输入里多一行“他不在电脑前，在外面用手机和她说话” |
| 手机→电脑 | `{"type":"sleep","on":true}` 开始哄睡，`on:false` 停下；和对她说哄睡或停下使用同一套状态 |
| 手机→电脑 | `{"type":"enroll","opus"}` 一段录声纹的话；`{"type":"enroll","clear":true}` 清掉手机声纹 |
| 手机→电脑 | `{"type":"camera_frame","ts","trigger","facing","jpeg"}` 开启摄像头抽帧后，仅在前台或通话时于说话触发或每 25 s 抓一帧短边 512 px 的 JPEG（b64，纯内存不落盘），电脑以二进制上传 `mobile.camera` 转发给宿主；默认关闭 |
| 手机→电脑 | `{"type":"touch","gesture","intensity","duration_ms"}` 手机触觉事件（`near_ear`、`put_down`、`double_tap`、`pet`、`hold`），电脑以 `mobile.touch` 转发给宿主 |
| 手机→电脑 | `{"type":"biometrics","source","bpm","baseline_bpm","delta_bpm","trend","quality","ts_ms"}` 耳机心率（AirPods Pro 3 经 HealthKit 轻量 `.mindAndBody` 会话唤醒并在结束时 `discardWorkout()`，附标准 BLE `0x180D` 回退；15 s 或变化 ≥8 bpm 上报），电脑补齐秒级 `timestamp` 并以 `mobile.biometrics` 转发给宿主；默认关闭 |
| 手机→电脑 | `{"type":"health","ts","sleep","activity","workout","audio_exposure"}` 解锁态只读 HealthKit 聚合上报（纯 iPhone + AirPods Pro 3），各子块均可选、无样本时省略，电脑以 `mobile.health` 转发给宿主；默认关闭。`sleep` 为 iPhone 原生 `inBed`/`asleepUnspecified` 卧床时长估算（`night_key`/`bed_start_ts`/`wake_ts`/`in_bed_min`/`asleep_min`）；`activity` 含 `steps`/`distance_m`/`active_kcal`；`workout` 含结束 ≤30 m 且 ≥5 m 的新锻炼；`audio_exposure` 仅在 15 m ≥85 dB 或新事件时上报（3 h 冷却） |
| 手机→电脑 | `{"type":"life_state","ts","network","motion","head","device"}` 低侵扰生活与设备状态聚合上报，各子块均可选，电脑以 `mobile.life_state` 转发给宿主。`network`（`kind`/`constrained`）；`motion`（`stationary`/`walking`/`running`/`cycling`/`automotive`，持续 ≥45 s 才切换）；`head`（与头追共享耳机运动单例：`nod`/`shake` 8 s 冷却，`head_down`/`lying_side`/`lying_back` 持续 ≥120 s 才报、15 m 冷却）；`device`（低电量、充电/锁屏/扣放、深夜 23:00–05:00 充电锁屏 ≥15 m 置 `bedtime_settled`、可选 `focus_active`） |
| 两边 | `{"type":"got","ids":[…]}` 已收到。可附 `revs` 映射，避免早到的文字确认删除更新的语音版本 |
| 电脑→手机 | `{"type":"haptic","pattern","intensity","sharpness","bpm","duration_ms","turn_id"}` 宿主 `mobile.haptic` 下发的细腻触觉波形（`heartbeat`、`caress`、`kiss_tap`、`rhythm`、`nudge`、`stop`），由手机 CoreHaptics 合成播放，关闭震动开关时忽略 |
| 电脑→手机 | `{"type":"her","id","t","text","ms","opus","link","relay_stream","her","character"}` 她的一条话；没有声音时只有 `text`。同一个 `id` 再来一次是补上她的声音。`link`：她自己刷B站看到、想给他看的视频，`text` 是标题，点开就是这个链接。可选的 `relay_stream` 仅发给收到该实时语音流的手机；手机发现这条流已播过或正在播，就不再自动播放气泡 |
| 电脑→手机 | `{"type":"heard","id","text","ok"}` 他那段语音听成了什么；`ok=false`：声纹对不上，她没当成他说的 |
| 电脑→手机 | `reply` 带 `turn/text/final`，有语音时可带 `voiced:true`。`cancel` 表示该轮被打断 |
| 电脑→手机 | 通话中 `speech` 带 `turn/on`。播放开始为真，桥的发送队列排空并预留播放尾时后为假。`reply.audio_done` 也可通知结束。iPhone 对同轮只计时一次，结束后再留字幕 2 秒，换轮、打断或挂断时取消旧计时 |
| 电脑→手机 | `{"type":"state","name","character","avatar_id","awake","away","voiceprint","gates"}` 她的名字、角色标识、头像 ID（空串表示无头像）、电脑上的她醒着没有、他是不是离开了电脑、手机声纹录了几段；`gates` 对应宿主感官门禁（`{"camera","heart_rate","health_sleep","motion_activity","device_state","haptics"}`），宿主休眠、缺项或断线时按关闭处理。iPhone 端六项默认关闭，两端同时允许才采集或回应 |
| 电脑→手机 | `{"type":"avatar","id","jpeg"}` 新头像（160×160 JPEG，用 b64 编码）；如果手机在 `hello` 报了相同 ID，重连时不再发送 |
| 电脑→手机 | `state.sleep:true` 表示电脑支持哄睡；`{"type":"sleep","on":true}` 开始收听，`on:false` 表示已结束（可带 `note` 说明） |
| 电脑→手机 | `{"type":"voiceprint","count","error"}` 录声纹的结果，`error` 可以没有 |
| 电脑→手机 | `{"type":"here",…}` 电脑地址变了 |

`character` 是可选的稳定角色标识，缺失或为空时手机用名字分开保存聊天。`her` 消息里的 `her` 是入箱时的角色名，不随当前角色变动；空名且无标识的待送旧消息归档。手机发消息也可带 `her` 和 `character`，电脑在 `got` 和 `heard` 中原样返回，切角色后仍能更新原来的记录。

### 送到

- 电脑给每台手机留一个待送箱（最多 200 条），下面这些她的话放进去，直到手机回 `got`：她回他从手机发来的话；他离开电脑时（WifeBody 判断他不在电脑前）她说的话和她写给他手机的消息；App 在前台或通话中她说的话。每开一条会话（收到 `hello`）先把待送箱里的发过去，以后有了就发。
- 手机发出去的每一条留着，直到电脑回 `got`；没回的下次会话再发。
- 两边都按 `id` 去重：见过的不再处理，但照样回 `got`。

手机端与宿主均允许设备状态时，桥可在蓝牙重新连接后上报 `mobile.life_state.ble_returned_room`。当前宿主网关只转发获准的分区与部分顶层字段，未转发该顶层回屋事件。

### 消息与播放

她的文字、语音和分享链接通过 `her` 到达。同一 `id` 的语音补发会增加 `rev`。通话和哄睡走实时音频，背景在她讲话时降低音量。iPhone 开启自动播放后，通话、静音、哄睡和已中转的声音不会重复播放。

手机声纹与电脑麦克风的声纹分开。录音过短或过静会在桥上被退回。iPhone 收到无错误且数量增加的确认才推进下一句。语音消息根据 `stt.master` 判断是否继续送给她。

## iPhone 会话与电脑音频中转

数据线、无线 UDP、低功耗蓝牙可同时保持会话。消息和耳机音频分别按 USB > 无线 > BLE 仲裁。实时通话仍需 UDP，只有专用通道时可以发送语音消息。开启耳机中转后也可在专用通道上哄睡。首次蓝牙发现或断线重连可能需要把 App 带回前台。

电脑不必选播放端点也可以通过蓝牙聊天。只有选了端点、手机打开中转并确认 A2DP 就绪后，电脑才暂停本地 Wife 语音并采集选定的 WASAPI 输出。端点采集是镜像，不会关掉端点实体扬声器。耳机断开时手机不把中转改接手机扬声器，聊天会话继续。

- USB 走 Apple Mobile Device Service 的 `127.0.0.1:27015`，转到 iPhone 的 `127.0.0.1:24680`。电脑发 `WMR1` 和临时 X25519 公钥；手机用已有配对密钥封装自己的公钥并绑定电脑握手头。用共享密钥和配对密钥通过 WifeLink HKDF 派生两个方向的 ChaCha20-Poly1305 密钥，电脑第一次加密发包即证明它也拥有配对密钥。每段前有 4 字节大端长度。加密记录每方向从计数 1 开始，作为 12 字节大端 nonce，认证附加数据是 `WMR1`。每段上限 16 KiB。
- 蓝牙走 BLE GATT（服务 `7b5c9f10-3e4a-4b2c-9d61-57494645424c`，iPhone 作为外设，电脑扫描连接）：特征 `…9f11` 承载电脑→手机的带响应分帧写（握手、控制、剧本与会话消息），`…9f12` 承载手机→电脑的有序分帧通知（握手应答、控制回包与会话消息），`…9f13` 承载电脑→手机的无响应实时音频数据报（超 MTU 时回退到带响应写）。握手与 USB 同构但头改为 `WMB1`，HKDF info 改为 `relay/ble/1`。握手后每条加密记录显式带 8 字节大端序号 `n`（`nonce = 4 个 0 字节 ‖ n`，`aad = WMB1 ‖ n`），收方用 64 包滑窗防重放。每段加密记录上限仍为 16 KiB。
- 手机在握手应答的密文里声明 `messages:true`；支持会话的电脑在加密 `offer` 里回同一字段。没有共同声明则只做音频中转。手机与电脑分别用 `ping` 和 `pulse` 保持会话，不依赖音频的 `ready`。手机可同时声明 `media_20ms:true`；无响应写入上限足够时，电脑在 `active` 中宣布 `media_ms:20`，仅把媒体轨改为 960 帧一包。未协商或小 MTU 继续用 480 帧，其他音轨不变。
- USB 与蓝牙轨道 6 承载上述 UTF-8 JSON 会话消息，`route=0`；每方向的 `stream` 从 1 起按消息递增，`sample = 分片序号 × 2 + 是否为最后一片`，分片从 0 起且每片最多 512 字节。一条消息最多 4 MiB，按序拼好后才交给会话，断线丢弃半条。每次带响应写之间可发送独立的实时音频数据报，控制记录优先于后续消息分片，聊天送达仍由 `got` 确认。
- 无线复用已认证的 WifeLink 会话（含同一局域网 Wi-Fi 与蓝牙个人区域网 `172.20.10.x`）。包型 7 承载不重传的实时记录，单个数据报不超过 1200 字节；通过现有可靠消息 `relay-record` 发送剧本和播放控制。公网 IPv6 默认不发送电脑音频，可在电脑上明确开启。USB、无线和低功耗蓝牙可以同时就绪，按 USB > 无线 > 蓝牙优先级只选一条播放；切换时旧缓存清空。
- 每条记录正文先放大端 `u8 track, u64 route, u64 stream, u64 sample`。轨道 0 是控制 JSON，1 是电脑立体声，2 是 Wife 单声道，3 是哄睡立体声，4 是定位剧本 JSON，5 是宿主渲染的立体声。音频默认每包 480 帧，USB 用交错 16 位小端 PCM，蓝牙和无线用 48 kHz Opus。采样位置以 48 kHz 为准，也用来判定漏包和乱序。剧本内部的位置和事件保留合成时的采样率，记录头标注该句在整条轨里的起点。
- 手机用自己的输出样本推进轨迹，并回传 `progress` 和 `played`。按流打断会清除未播音频、轨迹。本地头追只更新听者朝向；伸手摸头或贴耳的短段使用头部相对坐标。媒体和哄睡不经过头追定位，仅与 Wife 音轨做独立音量和总混音限幅。
- 每次开启或重启采集为媒体分配新的流号，手机只播放 `active` 宣布的流。蓝牙媒体预缓冲约 60 ms；短欠载直接续播，长缺口用不超过 20 ms 的 Opus 补偿过渡后跳到最新媒体位置，不重新建流。

### 无墙声场与流量

- 播放端点用 WASAPI 回环镜像，固定 48 kHz 双声道。桥只按完整设备 ID 打开选定的回环，不使用电脑麦克风。`bt_pan` 表示本地蓝牙或 USB 个人热点，向宿主申请时映射为 `network=bluetooth`。公网 IPv6 标记 `metered=true`，电脑与宿主均须允许。热点用量保护另由电脑管理。
- 宿主与手机统一 `reverb=0.0`，桥不添加效果。真实拟音由宿主混入音频，不生成白噪声。常规立体声直接播放，手机不重复空间化。
- 单声道如附有 `relay.script`，`stream_id` 指向音频流，`sample` 缺省为 0。剧本含 `rate/start/frames/voiceFrames/moveFrames/positions` 和可选 `contact`。`cup_ear` 或 `cupEar` 默认 `false`。启用时按距近耳的距离调节 460 Hz、1280 Hz 共鸣及 3100 Hz 以上柔化，14 ms 渐变，最后统一限幅。忽略 `roomMeters`、`reverb` 及拟音事件。没有剧本时不额外施加掌心滤波。
