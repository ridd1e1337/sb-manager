# Changelog

## Unreleased

## 0.1.0-alpha.175

- 修复部分机器的维护、健康检查和流量同步定时任务停摆、再也不运行的问题；更新后自动恢复。
- 核心更新检查改到北京时间 4–6 点。
- 新配置还没生效时再次更新脚本，不会再漏掉它。

## 0.1.0-alpha.174

- 新增、停用、删除分享不再重启 sing-box，别人的连接不会断；停用的人会被立刻断开。机器第一次有分享时仍会重启一次。
- 更新脚本带来的新配置等到北京时间 4–6 点（或下次改节点时）才生效，更新时不断开连接。

## 0.1.0-alpha.173

- 更新中途失败会自动回到上一版并启动核心；以前有几种失败会让核心一直停着。
- 一个域名续签失败不再连累其他域名；上次没能启用的新证书会补上。
- 重建 Cloudflare 隧道时先建好新的再删旧的，失败就保持原样；托管隧道的路由会跟着节点改端口。
- 防火墙改动没确认就重启的机器，开机后自动撤销；读不到另一个脚本的节点端口时不再改防火墙。
- 操作失败时不再重启没有变化的隧道和 443 分流。
- 读取命令不用等正在进行的操作，状态和分享列表读得更快；`sb firewall undo` 随时能用。
- 定时更新检查不再漏掉 cloudflared；更新完成后不再继续显示「待切换版本」。

## 0.1.0-alpha.172

- 防火墙可以选择放行哪些端口：`sb firewall ports --all` 列出所有对外端口，`sb firewall ufw --only <端口>` 只开放 SSH、80、443、节点和选中的端口，Docker 发布的端口也一并管住。3 分钟内没有 `sb firewall confirm` 就自动撤销。
- 修复旧 UFW 规则残留时启用防火墙会断开整台机器的问题。
- 修改节点的端口或传输方式后，它的 Cloudflare 隧道自动跟上；更新不了时撤回修改。
- 分享用户可以只给 Cloudflare 节点（面板「分享」里的开关）。

## 0.1.0-alpha.171

- 节点用户默认不能再通过节点访问这台机器自己的 127.0.0.1、内网和云厂商元数据地址；需要时用 `sb route private allow` 放开，分享用户始终禁止。端口转发、VPN 节点和按 IP 写的分流规则不受影响。
- 更新包带签名：下载后先核对签名和每个文件，没有签名、被改过或比已装版本旧的一律不执行。
- Alpine（OpenRC）上 sing-box 改用普通账户运行。
- 通知的 Token 和 Webhook 地址不再出现在进程参数里；日志目录和分享用户的名单文件不再能被内核账户改写；下载来的 Caddy 用低权限检查。
- `guest list --json` 新增 `uncounted`：有几条分流规则会让分享用户的流量绕过计数。

## 0.1.0-alpha.170

- 分享用户：`guest list --json` 多了每个人当前的来源 IP（`ips`），名单里可以给某个人禁止若干来源地址（`blocked`），只影响他自己，改动时不重启内核。
- 有分享用户的机器会在本机回环地址上开启 sing-box 的连接列表接口（随机端口和密钥），更新后内核会重启一次。

## 0.1.0-alpha.169

- 把带有 Shadowsocks 2022（AES）节点的机器分享给朋友时，节点会自动切到多用户模式，每人一把独立密钥；切换后你自己的链接会变，更新订阅即可。

## 0.1.0-alpha.168

- 内核不自动加载模块的机器上，分享用户的流量计数现在也能建立。

## 0.1.0-alpha.167

- 修复分享用户的流量读数始终为 0。

## 0.1.0-alpha.166

- 新增 `sb guest`：网页面板「分享」页给每个朋友在这台机器上建一套独立密码，按人统计流量，可以单独停用；管理员自己的链接、订阅和 Sub-Store 来源里不包含它们。
- 按人统计需要 nftables；默认出口不是直连的机器不统计。

## 0.1.0-alpha.165

- 修复 `sb unlock` 提示「未知命令」，以及旧版 jq（1.5 / 1.6）上检测出错。
- 修复旧版 jq（1.5 / 1.6）上「证书状态」和「网站共用 443」报错。

## 0.1.0-alpha.164

- 新增 `sb unlock`：检测这台机器能不能用 ChatGPT、Claude、Gemini、Netflix、YouTube Premium、TikTok。
- `sb chain set … --domains 网站,网站`：只让这些网站从另一台机器出去，其余流量不变。
- 有按域名的分流规则时，客户端只发 IP 的 80/443 连接也会先识别域名再匹配。

## 0.1.0-alpha.163

- 新增链式代理 `sb chain`：给现有节点加一个专用用户，它的流量依次经过其他机器再出去；不用开新端口，一次写入只重载一次核心，原有用户不受影响。面板的「线路」页用它一键建成。

## 0.1.0-alpha.162

- `sb share ID --json`：一次给出分享链接、要手填的设置和各客户端配置文件的内容，面板的分享窗口用它显示二维码和下载按钮。
- 添加节点表单标出协议需要的最低核心版本，核心太旧时面板会提前说明。

## 0.1.0-alpha.161

- 新增 5 种 VPN 服务器节点：WireGuard、OpenVPN（需 1.14 核心）、IKEv2、SSTP、MASQUE（需 1.15 核心，目前是预览版）。sing-box 在用户态运行它们，服务器不需要虚拟网卡和转发规则；用户、到期时间、流量统计与其他节点一致。`sb share` 给出 WireGuard / OpenVPN 配置文件，或系统 VPN 设置里要填的内容。
- 内置的备用核心版本更新到 1.14.11；已有协议在 1.14.11 和 1.15.0-beta.6 上都通过核对。
- VPN 账号一般只供一台设备使用，不进 Sub-Store，也不再作为“订阅缺少节点”提示。
- 修复：复制（`sb node clone`）通用 VMess、Hysteria v1 和端口转发节点时丢失设置或失败；机器上有这些节点时安装脚本少加载了对应协议。

## 0.1.0-alpha.160

- 更新脚本不再断开节点：核心程序、服务定义和配置都没有变化时，核心、Cloudflare Tunnel 和 Nginx 复用入口保持运行；以前每次更新（包括每日自动更新）都会先停再启。
- 证书续期不再重启 sing-box：它自己会重新加载证书文件。
- 443 复用入口（Nginx）的路由变化改为平滑重载，不再先停后启；端口不变时已有连接保留。

## 0.1.0-alpha.159

- `sb firewall ufw --listening`：启用 UFW 前先放行本机正在对外使用的所有端口，现有服务不会中断；配合 `--dry-run` 可先看清单。
- 面板可以直接处理脚本报告的问题：`sb panel schema` 新增 `fixes`，按问题代码给出处理命令。
- 修复：`sb firewall status` 把未启用的 UFW 显示成运行中。

## 0.1.0-alpha.158

- 修复：删除或停用机器上最后一个节点后，中心 Sub-Store 的来源没有被清空，订阅里留下一个已经不存在的节点。

## 0.1.0-alpha.157

- 面板「一键搭建节点」的节点名称默认填成「地区 + 机器名」（如 `SG Oracle lingyun`），不再落到协议默认名。

## 0.1.0-alpha.156

- 新增 `sb tunnel new <PRESET> <DOMAIN> [--name N] [--address A]`：选一种预设、给一个域名，一步建好经 Cloudflare 的节点和固定隧道，失败时撤销刚加的节点；`sb tunnel presets [--json]` 列出预设（`vless-ws`、`vmess-ws`）。面板隧道页新增「一键搭建节点」。

## 0.1.0-alpha.155

- CF 优选支持匹配多域名 Tunnel 路由的 VLESS、VMess，保留手动入口。

## 0.1.0-alpha.154

- CF 穿透节点支持统一优选入口，保留手动地址，变更后自动同步订阅。

## 0.1.0-alpha.153

- 隧道给非 Cloudflare 类型的节点写入域名时，同时把客户端地址标为手动，避免之后被本机 IP 覆盖（sing-box 节点不受影响）。

## 0.1.0-alpha.152

- `sb tunnel auto` 和 `sb tunnel quick` 在本机还没有 cloudflared 时自动安装，不再要求先运行 `sb cloudflared install`。

## 0.1.0-alpha.151

- 隧道回源地址改由内核模块决定（`tunnel_node_origin_h2`）；sing-box 节点仍是明文 HTTP，行为不变。

## 0.1.0-alpha.150

- 新增 `sb tunnel nodes [--json]`，列出能走 Cloudflare Tunnel 的节点；面板隧道页的节点下拉改用它。
- 修复：`sb tunnel auto|quick|setup` 对不存在或不支持的节点会继续执行；现在直接报错退出。

## 0.1.0-alpha.149

- 新增节点类型 `vless-ws-cf`（VLESS + WebSocket，经 Cloudflare Tunnel 或 CDN）：`sb node add vless-ws-cf`，用法与 `vmess-ws-cf` 相同，可直接用 `sb tunnel auto`。`schemas/node-form.json` 同步新增该类型。

## 0.1.0-alpha.148

- 新增 `sb tunnel auto <节点> <域名>`：用已保存的 Cloudflare API Token 自动建隧道、配置回源和 DNS，不用再打开 Cloudflare 控制台；Token 需加「账户 → Cloudflare Tunnel → 编辑」。停用隧道或删节点时自动清理。菜单「CF Tunnel」第 3 项改为一键固定隧道，其后各项顺延。
- 删除正在走隧道的节点时一并停止 cloudflared。

## 0.1.0-alpha.147

- 面板功能页的文字精简：标题去掉括号里的补充（「Reality 偷自己」「TLS 节点共用 443」），说明缩成一行，其余细节放进 `help`，由面板在需要时展开。
- 核心「状态」在面板里显示为中文（如「未运行（没有节点）」）；「服务」卡片的「查看日志」固定显示为按钮（`menu: false`）。
- `schemas/panel.json` 新增两个可选提示：区块的 `help`、动作的 `menu`。不影响命令和输出。

## 0.1.0-alpha.146

- 新建或编辑入站时可单独关闭中心 Sub-Store 同步。关闭最后一个入站时清空已推送的链接，保留来源设置。

## 0.1.0-alpha.145

- systemd 维护任务首次触发时间从开机后 5 分钟提前到 30 秒，等待网络就绪后检查公网 IPv4，后续仍每 15 分钟运行。OpenRC 调度不变。

## 0.1.0-alpha.144

- 继续与 xray-manager 合并源码：另有 20 个模块（证书、状态、节点、导出、订阅、Sub-Store、OpenList、Reality 回源、管理脚本更新、卸载、维护、菜单等）里与内核无关的函数改为共用；随内核而异的函数移到同名的 `lib/*_engine.sh`，由对应模块自动加载。共用源码从 33 个文件增加到 54 个，约 14000 行。命令、参数和输出不变。
- 面板功能页定义里两边相同的 14 个区块和节点操作移到 `schemas/panel-shared.json`，`sb panel schema` 输出时拼回，输出内容不变。
- 新增内部变量 `SBM_PRODUCT_TITLE` / `SBM_SUBSTORE_DEFAULT_PORT` / `SBM_MANAGER_UPDATE_UNIT`，`SBM_REALITY_ORIGIN_XVER` 的默认值移到 `lib/common_engine.sh`。配置回滚时的临时备份文件名由 `singbox` 改为 `config`（只在一次命令内使用）。

## 0.1.0-alpha.143

- 与内核无关的 33 个模块（BBR / TCP 调优、防火墙、Caddy、隧道、通知、网站共用 443、流量统计、健康检查等）改为与 xray-manager 共用同一份源码：只在本仓库修改，`./sync-shared.sh` 生成 xray-manager 的副本（仅替换产品名），`shared-files.txt` 是清单。使用上没有变化。
- 为此新增内部变量 `SBM_CORE_LABEL` / `SBM_CORE_BIN` / `SBM_CORE_LOG` / `SBM_CORE_ERROR_LOG`（共用模块用它们指代内核）；Hysteria2 UDP 缓冲的 sysctl 文件名不变（`/etc/sysctl.d/99-hysteria.conf`）。

## 0.1.0-alpha.142

- 新建 Reality 节点或修改握手目标时，目标解析到 Cloudflare 就拒绝：未认证的连接会被原样转给目标，别人能借这台服务器白用 Cloudflare、刷你的流量，而 sing-box 没有 Xray 那样的回落限速。已有节点不受影响。

## 0.1.0-alpha.141

- 面板「与本机网站共用 443」表单改成看得懂的样子：伪装网站从手填改为下拉选择，选项由新增的 `sb reality scan --json` 给出（本机直连的网站，以及 DNS 凭据能管理的每个 Cloudflare 区域下的新子域名 `static.区域`，解析和证书自动处理）；说明、字段名和确认文字改成大白话，字段顺序为伪装网站 / 节点 / 跳转地址。

## 0.1.0-alpha.140

- 面板「查看本机网站」（`reality scan`）点了没反应：它缺少 `show`，被当成静默开关执行，扫描结果不显示。现在在弹窗里显示结果。

## 0.1.0-alpha.139

- `sb reality status --json` 改为看 443 上是否有 Caddy/Nginx 来决定是否提供「一键建站」（只读 `ss` 和状态，更快）；0.1.0-alpha.138 的 sb 缺少本机网站检测函数，会在已有网站的机器上误报可以一键建站。

## 0.1.0-alpha.138

- 面板功能页整理（`schemas/panel.json`）：「Reality 伪装站」改为「Reality 偷自己（用本机网站伪装）」，只放 Reality 相关按钮，
  显示当前方式、伪装域名、节点和占用 443 的网站程序；「一键建站」只在本机还没有网站时出现，有网站时主按钮是「与本机网站共用 443」。
  「443 端口复用」与「与现有网站共用 443」合并为「TLS 节点共用 443（Reality 不需要）」。
- 新增 `sb reality status --json`（mode / domain / node_id / server / web_server / offer_setup；web_server 是占用 443 的 Caddy 或 Nginx），供面板判断显示哪些按钮。
- `sb mux setup` 在 Caddy 机器上不再把现有 Caddy 换成带 L4 插件的版本（官方构建接口已无法提供，返回 400，且会替换官方 APT 版 Caddy），
  改为直接提示：Reality 节点用 `sb reality attach`，其他 TLS 节点用独立端口。已带 L4 的 Caddy 照常接入；移除 `--build-caddy` 本机编译。

## 0.1.0-alpha.137

- `sb reality attach` 支持 Nginx 网站（与 xray-manager 0.1.0-alpha.60 对齐）：nginx.conf 的 http 块加一行带标记的 include，
  回落入口 `127.0.0.1:端口` 上只有直连本机的网站和伪装域名完成握手，其他名字由 `ssl_reject_handshake` 拒绝，不出示证书。
  `nginx -t` 通过后才 reload，失败整体回滚，`sb reality detach` 原样撤掉。新子域名做伪装时证书由 `sb cert`（Cloudflare DNS）
  签发，续期后自动 reload Nginx。需要 Nginx 1.19.4 以上。`scan`/`resync` 同样支持 Nginx。
- Caddy 方式的伪装子域名证书不再只允许 TLS-ALPN 验证，80 端口的 HTTP 验证也可用。

## 0.1.0-alpha.136

- Reality 与网站共用 443 改为直接用本机已有的 Caddy（与 xray-manager 0.1.0-alpha.58 对齐），不再另起伪装站 Caddy，也不再安装 Caddy：
  `sb reality attach 伪装域名 [--node ID] [--redirect URL]`（面板「Reality 伪装站 → 与本机网站共用 443」，菜单 `reality → 4`）。
  同一台机器上套 Cloudflare 和不套的网站可以混用：Cloudflare 来源的 443 照常进网站，其他来源进 Reality；未认证连接交给
  Caddy 新增的本机回落入口，直连本机的网站在那里照常打开（sing-box 不传 PROXY 协议，这部分访客在网站日志里是 127.0.0.1），
  套 Cloudflare 或指向别处的网站只给占位证书。伪装域名可用直连本机的网站，或新的灰云子域名（Caddy 申请证书）。
  Caddyfile 的修改带标记并记录，`sb reality detach` 原样撤掉；修改后先 `caddy validate`、失败整体回滚。
- 新增 `sb reality scan`（列出本机网站及是否套 Cloudflare）和 `sb reality resync`（接入之后新加的直连网站）；
  每日维护自动给新加的 Cloudflare 网站补上占位证书，健康检查提示未接入的直连网站。需要 Caddy 2.7 以上；Nginx 随后支持。
- `sb reality setup 域名 --cloudflare-origin` 现在等同于 `attach`；alpha.135 方式的入口仍可查看和解除，健康检查提示改用新方式。

## 0.1.0-alpha.135

- Reality 新增「网站在 Cloudflare 后」方式（与 xray-manager 0.1.0-alpha.57 对齐）：
  `sb reality setup 伪装域名 --cloudflare-origin [--node ID] [--redirect URL]`，面板「Reality 伪装站」里同名一项，菜单 `reality → 4`。
  适用于本机网站都套 Cloudflare、源站只放行 Cloudflare 的机器：网站继续占用 443，nftables 只把非 Cloudflare 来源的 443
  重定向给 Reality 节点（对外端口 443），直连节点端口丢弃；未认证连接交给只认伪装域名的独立本机 Caddy（证书走 TLS-ALPN
  自动续期），探测者看不到网站证书。一次完成灰云 DNS（有 Cloudflare 凭据时）、节点、重定向、开机加载、UFW 放行和伪装站，
  失败整体回滚；Cloudflare 地址段随每日维护更新，重定向表丢失时自动重新加载。`sb reality status` 与健康检查会报告重定向规则缺失、
  UFW 没有放行节点端口、伪装站停止或证书将过期。`sb reality detach` 全部撤掉并删除脚本添加的 DNS 记录。

## 0.1.0-alpha.134

- 每日证书续签检查（`sb cert renew`，定时器 `sb-acme-renew`）不再无条件重启 sing-box：只有 acme.sh 真正换了证书时才重新部署并重启。
  之前每天都会重启一次，所有客户端连接（尤其 AnyTLS 这类长连接复用）在随机时间整体断开。

## 0.1.0-alpha.133

- 节点新增「对外端口」：`sb node add … --public-port N`、`sb node set ID --public-port N|none`，表单「高级」里同名一项。
  分享链接、订阅、Sub-Store 和各客户端配置写这个端口，sing-box 仍监听节点自己的端口。用于本机防火墙把公网端口重定向到节点端口的场景，
  例如网站只放行 Cloudflare、其余来源的 443 由 nftables 重定向给 Reality 节点。与节点端口相同或填 `none` 即清除；TCP/SNI 复用的路由仍以复用入口端口为准。

## 0.1.0-alpha.132

- `sb node list --json` 遮蔽节点扩展里的私钥（ECH 密钥、Reality 私钥、内联证书私钥）：只显示它们存在，不输出内容；`sb node show` 不受影响。
  带有遮蔽值的扩展不能写回（会被拒绝），修改请用扩展补丁参数。
- 记录最近一次 Sub-Store 导出时被跳过的节点及原因（`exports/substore.excluded`）：`sb status` 的异常列表里出现 `substore_excluded` 警告，
  `sb node list --json` 给这些节点加上 `substore_excluded`。端口转发节点本来就没有客户端，不计入。

## 0.1.0-alpha.131

- `sb node set` 新增 `--sing-box-inbound-patch` / `--sing-box-outbound-patch`：只改扩展里的几项（`{"set":{"a.b":值},"unset":["c.d"]}`），不必回传整段扩展；
  网页面板编辑节点时改用它，命令和执行记录里不再出现扩展中的私钥。
- `sb --dry-run node add …`：预检。校验参数、生成配置并交给内核检查，然后列出哪些客户端能用这个节点，不保存任何改动；域名还没有证书时跳过内核检查并说明。
- `sb node compat ID [--json]`：逐个尝试导出，列出分享链接 / Sub-Store、sing-box、mihomo 能否使用这个节点及原因；功能页的节点菜单里新增「客户端兼容性」。
- `sb node schema`：新增 `patch_flags`、`check`、协议的 `presets`（常用组合）与字段的 `when_any`（多组显示条件之一）。
- 表单里 Cloudflare WebSocket 模板的类型名改为 `vmess-ws-cf`（命令行的 `vmess` 仍然可用），与通用 VMess（`vmess-std`）区分开。

## 0.1.0-alpha.130

- 新协议：
  - `sb node add vmess-std`：通用 VMess（状态里的协议名为 `vmess`），可选 TLS（`--security none|tls --domain`）、传输与多路复用；分享链接为 v2rayN 格式。
    原来的 `sb node add vmess` 仍是 VMess + WS（Cloudflare）模板。
  - `sb node add hysteria`：Hysteria v1，`--up-mbps`、`--down-mbps`（服务端视角，客户端自动对调）、`--obfs xplus`；可导出分享链接、sing-box 与 mihomo。
  - `sb node add direct --port N --target HOST:PORT [--network tcp|udp]`：端口转发；`sb node add redirect|tproxy --port N`：透明代理入口。
    这类节点没有用户和客户端配置，只负责监听，不会改动主机防火墙。
- `--ech 域名|none`（添加与修改节点）：自动生成 ECH 密钥，服务端密钥写入入站扩展、客户端配置写入出站扩展；用于使用域名证书的节点。
- `sb node schema`：新增上述三种协议；Hysteria2 伪装可选反向代理（改写 Host）、本地目录、固定内容；ShadowTLS 可按 SNI 指定握手目标；
  TLS 节点可填 ECH；Hysteria v1 的 QUIC 窗口等选项。字段新增 `key_by`（多行表格写成以某一列为键的对象）。
- 以上均用 sing-box 1.14.4 验证：在隔离目录里执行添加节点、生成配置、`sing-box check` 并跑真实流量。

## 0.1.0-alpha.129

- `sb node schema`：对照 s-ui 的入站表单补齐第一批选项，全部是结构化字段：
  - Trojan：可选传输（WebSocket、gRPC、HTTPUpgrade、HTTP/2）、uTLS 指纹、ALPN、TLS 版本范围与加密套件、多路复用、回落地址。
  - VLESS：多路复用、最高 TLS 版本与加密套件；gRPC / HTTP/2 传输的空闲超时、Ping 超时，gRPC 的无流 Ping，HTTP/2 的请求方法。
  - 多路复用（VLESS、Trojan、Shadowsocks）：填充、TCP Brutal 及上下行带宽。
  - AnyTLS：填充方案（每行一条）、ALPN、TLS 版本与加密套件。TUIC：认证超时。
  - 监听选项：TCP 保活（关闭、空闲、间隔）、UDP 会话超时；SOCKS / HTTP / Mixed 增加 TCP Fast Open 与多路径 TCP。
- Trojan 分享链接改为按实际客户端配置生成：传输、路径、Host、gRPC 服务名、ALPN、指纹都会写进链接（未设置时与原来一致）。
- 以上选项已用 sing-box 1.14.4 验证（配置检查加真实流量）。

## 0.1.0-alpha.128

- `sb node schema`：每个字段标明现有节点里对应的值在哪里（`from`）、创建后能否修改（`edit`、`create_only`），并给出修改命令（顶层 `edit`），
  网页面板据此用同一张表单编辑节点，只提交改动过的项。
- `sb panel schema` 新增页面：隧道（Cloudflare Tunnel、多域名路由、cloudflared 程序）、网站与端口（443 端口复用、与现有网站共用 443、
  Reality 伪装站、OpenList）；流量页新增流量分组，系统页新增健康检查阈值、备份与清理。状态值带中文说明（`map`），令牌类字段标记为 `secret`，
  节点下拉可按协议筛选（`source.filter`），节点列表可点选（`tags` + `source`）。去掉节点菜单里的简易「编辑」。

## 0.1.0-alpha.127

- `sb node schema` 升到 version 3：字段按 3x-ui「添加入站」的顺序和分节重排（启用、备注、协议、监听、端口、总流量、流量重置、到期时间，
  然后是客户端、协议设置、传输、安全、嗅探、高级）。新增字段类型 `radio`（按钮组）、`tags`（多选），以及 `random`、`generate`、`auto`、
  `value`、`suffix`、`invert`、`readonly`、`top` 和 `post`（节点创建后接着执行的命令，如流量额度、到期时间）。

## 0.1.0-alpha.126

- `sb node add` 新增 `--uuid`、`--password`、`--short-id`：指定首个用户的 UUID / 密码和 Reality Short ID（默认仍自动生成），
  便于沿用其他面板的凭据，也供网页面板在表单里显示和重新生成。Shadowsocks 2022、ShadowTLS、Snell 的密钥有固定格式，不能指定。

## 0.1.0-alpha.125

- `sb panel schema` 的「系统」页去掉「卸载」：卸载改由网页面板内置提供（在脚本页顶部和机器设置里），对任何版本的脚本都可用。

## 0.1.0-alpha.124

- `sb panel schema` 的「系统」页新增「卸载」：在网页面板里卸载本脚本及其管理的核心，可选择同时删除全部数据。

## 0.1.0-alpha.123

- 新增 `sb panel schema`（来源 `schemas/panel.json`）：描述网页面板的功能页——用户、流量、出站与分流、系统，
  以及节点的编辑、到期、复制、轮换——每页显示哪些状态和表格、有哪些操作、操作对应的命令和参数。
  面板据此生成界面，脚本的功能与网页保持一致；新增或修改命令时须同步更新该文件。

## 0.1.0-alpha.122

- 新增 `sb substore remote status --json`：输出是否已连接中心 Sub-Store、来源名、显示名、标签、上次推送时间和最近一次失败原因
  （不包含后端地址），供网页面板显示同步状态。

## 0.1.0-alpha.121

- 修复 `sb cert status` 在 jq 1.6 上报语法错误（`label` 是 jq 的保留字）。

## 0.1.0-alpha.120

- 证书的 DNS-01 验证新增三家服务商：阿里云、腾讯云 DNSPod、NameSilo（原有 Cloudflare 不变）。
  `sb cert setup <cloudflare|aliyun|dnspod|namesilo> --email EMAIL --stdin` 配置凭据，凭据从标准输入读取，不进入进程列表；
  `sb cert status` 以 JSON 输出当前服务商。签发、每日自动续期和部署到节点沿用原有流程。
  只有 Cloudflare 会自动创建节点域名的 A/AAAA 记录；其他三家只用于证书验证，域名解析需自行指向本机。
  NameSilo 的记录生效较慢，签发时会等待 15 分钟。

## 0.1.0-alpha.119

- `sb node schema` 不再包含任何 JSON 输入字段，也去掉了「专家」分组：面板的添加节点表单里不会出现需要手写 JSON 的地方。
  原始配置片段仍可通过命令行参数使用。

## 0.1.0-alpha.118

- `sb node schema` 升级为第 2 版：字段带分组（基础 / Reality / 传输 / TLS / 性能与混淆 / 高级 / 备注与标签 / 专家）、
  显示条件（例如选了 WebSocket 才出现路径和 Host）和更明确的选项文字，供面板生成类似 3x-ui 的分步表单。
  sing-box 的传输（WebSocket / gRPC / HTTPUpgrade / HTTP）、ALPN、uTLS 指纹、Hysteria2 带宽、TUIC 参数等没有专用命令行参数的选项，
  在描述里以“写入入站 / 客户端出站扩展的路径”给出，由面板自动拼成 `--sing-box-inbound-json` / `--sing-box-outbound-json`，不需要手写 JSON。

## 0.1.0-alpha.117

- Debian/Ubuntu 安装依赖时只处理确实缺少的软件包：依赖已齐全时不再运行 `apt-get update`，
  软件源索引刷新失败时改用现有索引继续安装。此前任意一个第三方软件源异常或 apt 锁被占用，都会让安装和升级在第一步失败。

## 0.1.0-alpha.116

- 新增 `sb node schema`：以 JSON 输出 `sb node add` 支持的协议、每个协议的参数、输入类型和可选值
  （来源 `schemas/node-form.json`）。网页面板据此生成添加节点的表单，脚本新增参数后面板无需改动。
  新增或修改 `node add` 参数时须同步更新该文件。

## 0.1.0-alpha.115

- 添加/修改节点时，“客户端连接地址”改为选项：有域名时 1 域名（默认）、2 自动获取的本机公网 IP、3 手动输入；
  没有域名时 1 本机公网 IP（默认）、2 手动输入。

## 0.1.0-alpha.114

- 彻底卸载（`sb uninstall --purge` / 面板“删除程序及全部数据”）时，列出本脚本在 Cloudflare 创建的 A/AAAA 记录并询问是否一并删除。
  只按创建时打上的标记识别，手动创建或仅被复用的记录不会删除；Cloudflare 不可达时只提示，卸载继续。普通卸载不动 DNS。

## 0.1.0-alpha.113

- 服务器换公网 IP（域名不变）后的处理：
  - `sb settings refresh-ip` 与面板“核心通用设置 → 服务器换了 IP”：重新探测公网 IP，把使用旧 IP 的默认地址和节点连接地址
    换成新 IP，更新本机在 Cloudflare 上的 A/AAAA 记录，并刷新分享链接、订阅和中心 Sub-Store 来源；
  - 每 15 分钟的维护任务自动检查：两个独立服务报告相同的新 IPv4 时自动执行同样的更新；DNS 未更新成功会在后续检查中重试；
  - 只改“属于本机”的 DNS 记录：带本管理器标记的，或仍指向本机旧 IP 的；指向其他服务器、开启橙云的记录不动；
  - 申请证书/接入域名时，遇到仍指向本机旧 IP 的记录会自动改指，不再报“已有指向其他地址的记录”。
  证书按域名签发，换 IP 后继续有效，无需重新申请。
- 新增 `sb cert delete 域名` 与证书菜单“删除证书”：删除证书文件并停止续签；仍被节点或网站使用时拒绝并列出使用者。

## 0.1.0-alpha.112

- 移除核心回滚：`sb core rollback` 与面板中的回滚项。磁盘上只保留正在使用的 sing-box 核心；（此前默认已只保留当前版本，现在去掉回滚入口和历史记录文件。）
  需要旧版时用 `sb core update 版本号`。升级时先用新核心校验配置、启动失败自动切回的保护不变。

## 0.1.0-alpha.111

- 不留垃圾：删除节点或用户时同时删除其导出的客户端文件（含凭据）；定期维护会清掉已不存在的节点/用户的导出目录。

## 0.1.0-alpha.110

- 性能：单节点分享的客户端文件（sing-box/Xray/mihomo 配置）按内容缓存。节点、凭据、共享设置或核心程序未变化时
  直接复用，不再重新生成；任一变化即失效。导出文件与终端输出和之前逐字节一致。

## 0.1.0-alpha.109

- 稳定性：排查全部“管道读端提前关闭”的写法（与 alpha 上一版 Sub-Store 菜单退出码 141 同类）。管道末端的
  `grep -q` 改为读完整个输入的 `pipe_has`，`head`/带 `exit` 的 awk 改为不提前退出的等价写法，避免 pipefail 下
  把“已匹配”误判为失败（例如 UFW 状态、端口占用、版本校验）或中止操作。
- 性能：分享链接按内容缓存（节点、凭据、公网入口设置任一变化即失效，带警告的结果不缓存）。`share all`、
  Sub-Store 链接导出、订阅刷新和中心 Sub-Store 推送在节点未变化时不再为每条链接重复运行约 30 次 jq；
  `share all` 不再把每条链接生成两遍。输出与之前逐字节一致。

## 0.1.0-alpha.108

- 修复：已接入中心 Sub-Store 时打开“Sub-Store 订阅管理”菜单直接中止（退出码 141）。菜单顶部的状态改用单行函数，
  不再经管道截取多行输出。
- 重新连接或更换中心 Sub-Store 时，来源名和显示名默认沿用当前值；提示改名会在中心新建来源。

## 0.1.0-alpha.107

- 移除故障诊断与修复：面板入口、`sb doctor`、`sb repair`、`sb probe` 及只为它们服务的检查函数。运行状态、
  运行日志、健康监控和操作时的配置校验与自动回滚不变。
- “VPS 与网站运维”从 10 项整理为 5 项：1 新 VPS 一键初始化（含组件状态）、2 防火墙与 SSH 防护、
  3 网站与 443 共用（REALITY 与本机网站 / 多节点 SNI 分流 / OpenList）、4 网络调优与测速、
  5 程序与缓存维护（Caddy、缓存与日志、支持的系统）。
- 彻底卸载改为 y/N 确认，不再要求输入 DELETE。
- 主菜单其后各项前移：10 运行日志、11 核心通用设置、12 VPS 与网站运维、13 节点流量与限速、14 通知与健康监控、
  15 卸载管理器、16 Sub-Store 订阅管理、17 出站、WARP 与分流。

## 0.1.0-alpha.106

- 移除“完整客户端配置”：主菜单第 5 项、节点创建后“生成完整客户端配置”入口与 `sb export config`。每个节点的分享链接、
  二维码、客户端文件（主菜单 4）和动态订阅不受影响，`sb export outbounds` 保留。
- 主菜单去掉“节点与客户端 / 维护与扩展”分组标题，成为连续列表：5 TLS 域名证书、6 CF Tunnel、7 更新管理器与核心、
  8 sing-box API 与网页仪表盘、9 Hysteria Realm、10 运行日志、11 故障诊断与修复、12 核心通用设置、13 VPS 与网站运维、14 节点流量与限速、
  15 通知与健康监控、16 卸载管理器、17 Sub-Store 订阅管理、18 出站、WARP 与分流。文档中的面板路径同步更新。

## 0.1.0-alpha.105

- 修复：Sub-Store 链接导出在分享链接为空时写入空行。

## 0.1.0-alpha.104

- 移除节点模板与批量操作：面板“节点模板与批量操作”、`sb node template list|save|delete|add`、
  `sb node enable-all|disable-all`；状态中的 `node_templates` 自动删除。`sb node clone` 保留。
- 主菜单其后各项前移：17 卸载管理器、18 Sub-Store 订阅管理，19 出站、WARP 与分流。

## 0.1.0-alpha.103

- 移除备份与恢复功能：`sb backup`、`sb restore`、面板“13. 备份与恢复”、Telegram `/backup` 与
  `sb notify bot backup on|off`（状态中的 `notifications.bot.backup` 自动删除）。操作失败时的自动回滚快照不受影响；
  `sb substore backup|restore` 仍可备份 Sub-Store 数据。
- 主菜单 13 之后的各项前移一位：13 核心通用设置、14 VPS 与网站运维、15 节点流量与限速、16 通知与健康监控、
  17 节点模板与批量操作、18 卸载管理器、19 Sub-Store 订阅管理，`20` 为出站、WARP 与分流（原 22）；旧的 21 入口移除。
- 子菜单输入超出范围时提示“先输入 0 返回上一级”，避免把主菜单编号输在子菜单里。

## 0.1.0-alpha.102

- 修复：失败操作回滚时可能误报“自动恢复未完成”。trap 中调用的函数里，裸 `return` 继承的是触发回滚的失败状态；
  现统一改为 `return $?`（trap 外行为不变）。

## 0.1.0-alpha.101

- 新增 `sb substore remote set|push|status|disable` 与面板 `20 → 13`：接入已有的中心 Sub-Store，本机不必安装
  Sub-Store。本机节点作为中心的一个本地来源推送；首次创建时设置显示名和标签，之后只更新节点内容，保留中心的改名、
  标签与处理规则。每次成功的修改操作后按节点/凭据指纹判断，有变化才在后台推送，不拖慢操作；中心不可达只记录并在
  状态中提示。后端地址仅存于 0600 secret，可从标准输入读取。

## 0.1.0-alpha.100

- sb-manager uses sing-box only. Removed every remaining Xray code path: the
  legacy Xray service/binary cleanup, the Xray-only VLESS migration marker
  (`migration`), the `sb-xray` unit handling in setup and uninstall, the
  Xray profile format of the subscription server, and Xray references in
  help, messages and docs. Normalization drops fields of other cores
  (`settings.vless_engine`, `settings.xray_update_policy`,
  `settings.xray_api_port`, `xray_routing`, `nodes[].xray`) and removes VLESS
  nodes without TLS/REALITY, which sing-box cannot run, together with their
  credentials (a warning lists them).

## 0.1.0-alpha.99

- Performance: state migration, validation and the credential check are
  skipped when the state content and manager version match the last full
  init (`/run/sb-manager/.state-ready`); read-only commands such as
  `sb node list` and `sb routing` drop from 0.35 s to 0.15 s, and every panel
  page opens faster. A changed or corrupted state is still fully checked.
- Status/health: UFW and Fail2ban are probed concurrently and resource
  metrics are computed once per page (`sb status` about 20 % faster).

## 0.1.0-alpha.98

- No leftover files: a failed state normalization no longer leaves an empty
  `.state-normalize.*` in `/etc/sb-manager`; stale dot-temp files in the config
  and secrets directories are removed under the manager lock; the Xray-era
  `xray-config-check.log` and unused `user-usage.json` are removed by the
  legacy cleanup.
- Removed 13 unused functions.

## 0.1.0-alpha.97

- Performance: the state schema and the seven module validators run
  concurrently and are checked in the original order; a failing validator is
  re-run in the foreground so its message is unchanged. Node add 2.8 → 2.5 s,
  `sb config validate` 1.2 → 1.0 s, `sb status` 1.4 → 1.2 s.

## 0.1.0-alpha.96

- Remove the unused `/run/sb-manager/vless-cache` left by alpha.81/82 during
  the legacy cleanup on load.

## 0.1.0-alpha.95

- Performance (14 nodes): node add 5.0 → 2.8 s, node delete 3.1 → 2.75 s,
  `sb config validate` 2.4 → 1.2 s, `sb share` 3.6 → 2.6 s, `sb status`
  1.7 → 1.4 s. Render reads all scalar settings in one jq call; a state
  content is fully validated once per process (it was validated up to three
  times per operation); share exports run in parallel while the link is
  shown; status and health probe UFW/Fail2ban once per page instead of up to
  six times. Outputs are unchanged.

## 0.1.0-alpha.94

- Outbounds and routing (same model as xray-manager, implemented with
  sing-box): `sb outbound add|remove|test`, `sb warp --register` (WireGuard
  endpoint), `sb balancer set` (urltest/selector groups), `sb route
  add|remove|default|strategy|test`, `sb dns set`, `sb routing`. Rules accept
  domain:/full:/keyword:/regexp:/geosite: and CIDR/geoip:; geosite/geoip use
  SagerNet remote rule-sets downloaded and cached by sing-box itself
  (`/var/lib/sb-manager/sing-box/cache.db`). Panel menu 22.
- `sb outbound sub add NAME URL`: import a remote subscription as outbounds
  with an urltest group, refreshed daily; new `libexec/share_to_singbox.jq`
  converts vless/vmess/trojan/ss/hysteria2/tuic/anytls/socks/http links and
  rejects allowInsecure. Verified by round-tripping every sb-manager share link.
- `sb tools`: sing-box key generators, REALITY target check (TLS 1.3 and
  certificate coverage) and certificate hashes.
- Fix: the API dashboard HTTP client used `detour: direct`, which sing-box
  1.15 rejects.

## 0.1.0-alpha.93

- Telegram bot (same as xray-manager): `sb user tg NODE USER TG_ID` lets a
  bound user use `/me` (status, expiry) and `/link` (share link) in a private
  chat, scoped to their own users; expiry reminders 3 days ahead, once per
  expiry date, to the admin channel and the bound user; `/backup` sends a full
  backup to the admin chat when enabled with `sb notify bot backup on`.

## 0.1.0-alpha.92

- Subscriptions (same as xray-manager): without `?format` the client is
  detected from its User-Agent — Clash/mihomo/Stash/FlClash → mihomo,
  sing-box/SFA/Hiddify → sing-box, v2rayN/Shadowrocket/Happ/NekoBox → base64
  links; new `format=base64`; `Profile-Title` and `Profile-Update-Interval`
  headers; disabled or expired users receive a placeholder entry that says
  why. `sb subscription remark set '{name} | 剩 {days}天'` templates user
  subscription names (panel subscription menu 4).

## 0.1.0-alpha.91

- Same as xray-manager: `sb node clone SRC NEW` copies a node's settings with
  a free port and fresh credentials (REALITY keys included); templates and
  clone share one implementation.
- Users: `sb user add NODE --count N [--prefix P] [--days N]` adds a batch in
  one transaction; `sb user purge-depleted` deletes expired users;
  `sb user export|import` moves a user between nodes of the same protocol
  with unchanged credentials. Panel user menu 9–12. Per-user quotas, IP
  limits and delayed-start expiry need per-user counters that official
  sing-box does not provide (xray-manager has them).

## 0.1.0-alpha.90

- Share page (same as xray-manager): the link and QR come first; the sing-box
  and mihomo client files are exported independently, so a format that
  cannot express a node no longer hides the link or the others. mihomo
  configs are now offered for every protocol mihomo supports (not only Snell).
- Performance: port reservation checks use one jq pass; one shared jq socket
  model (`SBM_JQ_NODE_KINDS`) is used by validation, port checks and status.

## 0.1.0-alpha.89

- Panel onboarding (same as xray-manager): wizard steps accept Enter for the
  recommended choice instead of leaving the wizard; the VLESS wizard starts
  with a one-question REALITY + Vision path (port only, public IP detected).
  Verified: `2` → `7` → Enter → Enter yields a working node for sing-box and
  mihomo clients.

## 0.1.0-alpha.88

- Performance: rendered sing-box inbounds are cached by content (manager
  version, certificate directory, effective node, secret file bytes and, for
  Realm-enabled Hysteria2, the Realm settings and token) under
  `/run/sb-manager/render-cache`, pruned after a day; state validation runs as
  one jq pass. With 12 nodes a cached render drops from 9.0 s to 1.45 s and
  validation from 2.6 s to 0.6 s; output is byte-identical.
- Fix: `sb node add vless --security reality` and `sb node add shadowtls`
  no longer fail without `--handshake-server`; the target defaults to the SNI
  site (`www.apple.com` for ShadowTLS).

## 0.1.0-alpha.87

- Performance: `sb traffic status` (panel menu 16) formats the whole table in
  one jq pass instead of ~10 jq/awk calls per node (5.6 s → 0.7 s on a
  23-node test host, identical output); the panel node picker lists nodes
  with one jq call (2.6 s → 0.45 s).

## 0.1.0-alpha.86

- Fix: enabling Salamander/Gecko obfs on a Hysteria2 node created without
  obfs now generates the obfs password; previously the node rendered with an
  empty password. Verified with sing-box client traffic.
- Performance: `sb node list`, `sb status`, resource health checks and the
  panel header use one jq pass instead of several per node; listening
  sockets are sampled once per status call. Panel header refresh drops to
  ~0.03 s, status from 2.7 s to 1.5 s on the test host.

## 0.1.0-alpha.85

- Remove scratch files (`state.candidate.*`, `user-limits-before.*`,
  `xray-test.*`, `*.tmp.*`) older than ten minutes from the runtime directory
  whenever the manager lock is taken, so an operation aborted mid-way no
  longer leaves stale state copies behind.

## 0.1.0-alpha.84

- Add mihomo client export for every protocol (`export_mihomo_client_config`,
  panel client-config option 3, `mihomo` subscription format and bot `/sub`):
  the effective sing-box client outbound is converted by
  `libexec/singbox_to_mihomo.jq`, shared with xray-manager; fields mihomo cannot
  express are refused with a reason. Verified with mihomo v1.19.34 against
  sing-box VLESS TCP/gRPC Reality nodes.

## 0.1.0-alpha.83

- Split the project: sb-manager now runs every protocol, including VLESS, on
  sing-box only; Xray-core features move to the sibling project xray-manager.
  VLESS returns to sing-box (TCP + TLS/Reality, Vision flow, transports via
  `--sing-box-*-json`; share links follow the effective client outbound).
- Upgrading from alpha.72–82 migrates VLESS automatically: RAW + TLS/Reality
  nodes keep their UUID, Reality keys and links; nodes using Xray-only
  settings (XHTTP, mKCP, VLESS encryption, fallbacks, …) are disabled with
  their data kept and a migration note, and cannot be re-enabled here. The
  managed `sb-xray` service, its config and binary are stopped and removed
  before sing-box takes the ports back.
- Remove Xray-only features: `sb xray *`, Xray outbounds/WARP/balancers/routing,
  per-user traffic quotas, online-IP limits and usage statistics, and Xray/
  mihomo client exports. Per-user expiry, per-user subscriptions and the
  Telegram bot remain (bot commands without quota/IP/traffic).
- The shared-443 Reality website entry now runs on sing-box; a failed setup
  restores the previous sing-box config before restoring the website listener.

## 0.1.0-alpha.82

- Apply the shared log level and outbound IP strategy to Xray as well:
  `log.loglevel` follows the manager log level and the `direct` freedom
  outbound uses `UseIPv4v6`/`UseIPv6v4`/`UseIPv4` for prefer_ipv4/prefer_ipv6/
  ipv4_only. The panel entry is renamed to 核心通用设置.
- Reject `--sing-box-inbound-json` on VLESS nodes, which only Xray serves;
  `--sing-box-outbound-json` still customizes sing-box client exports.

## 0.1.0-alpha.81

- Speed up state changes with live per-user subscriptions (measured 32s → 5s
  with two subscriptions; unrelated changes skip rebuilding). VLESS client
  derivation, `xray -test` client checks and format conversions are cached
  content-addressed in a root-only runtime directory (pruned daily); user
  bundles record an input fingerprint and are rebuilt only when it changes,
  once per user per refresh, with their formats exported concurrently; the
  compatibility report covers only the subscribed user.

## 0.1.0-alpha.80

- Fix the VLESS and ShadowTLS wizards aborting with
  `SBM_RECOMMENDED_REALITY_SNI: unbound variable` after choosing Reality; the
  default (`www.apple.com`) is defined again in `lib/common.sh`.
- Fix VLESS creation from the panel failing with `--listen 目前仅用于
  socks/http/mixed`: `sb node add vless --listen IP` is now accepted, validated
  as an IP and written to the Xray inbound.

## 0.1.0-alpha.79

- sing-box no longer runs any VLESS node: `settings.vless_engine` accepts only
  `xray` or `disabled`, the sing-box VLESS inbound renderer and sing-box
  Reality key generation are removed, and Reality keys always come from
  official Xray (installed on demand).
- Legacy `sing-box` or missing engines migrate to Xray during state
  normalization; the next render installs Xray, restarts sing-box first to
  release ports, then starts Xray. UUIDs, Reality keys and share links are
  unchanged. `sb mux` with the sing-box backend still only forwards TCP by SNI.

## 0.1.0-alpha.78

- Fix `sb xray warp --register`: decode the WARP `client_id` as raw bytes for
  the WireGuard `reserved` field (jq `@base64d` decoded it as text and broke
  values above 127). Verified against Cloudflare registration with live
  traffic reporting `warp=on` through Xray's userspace WireGuard stack.

## 0.1.0-alpha.77

- Fix Xray configuration checks on Xray 26.x: the core now infers the config
  format from the file extension and rejected the manager's extensionless
  candidate files, so VLESS node changes and `sb xray config` failed. Checks
  now test a `config.json` copy in a private temporary directory (BusyBox
  `mktemp` has no `--suffix`), and client-profile failures report Xray's
  reason.

## 0.1.0-alpha.76

- Add Xray outbound management: native outbounds of any protocol with
  chaining (`--via` → `dialerProxy`), WARP via Xray WireGuard in userspace
  mode (`sb xray warp --register` or credential import), balancers with
  random/roundRobin/leastPing/leastLoad and automatic burstObservatory,
  routing rules by node, user, domain, IP, network or port, and a default
  exit. Outbound credentials stay in a 0600 secrets file.
- Add Xray per-inbound and per-outbound traffic counters (`sb xray traffic`).
- Add a Telegram command bot (`sb notify bot enable --admin ID`) restricted to
  the configured chat and an admin allowlist, with a fixed validated command
  set for status, users, traffic, enable/disable, renewal, quota, IP limit,
  usage reset and per-user subscriptions.
- Verify stats, online-IP and routing behaviour against Xray 26.11.9; warn
  that loopback-only listeners cannot enforce online-IP limits without
  PROXY protocol or trusted X-Forwarded-For.

## 0.1.0-alpha.75

- Add per-user live subscriptions (`sb subscription create ... --user
  NODE_ID:USER_ID`, panel user menu option 11). They contain only that user,
  send `Subscription-Userinfo` with upload, download, quota and expiry, stop
  serving node configuration while the user is suspended, and refresh usage on
  the periodic tick. Revocation removes the user bundle.

## 0.1.0-alpha.74

- Add per-user limits: `sb user limit` sets expiry for every multi-user
  protocol and, for VLESS on Xray, monthly or lifetime traffic quotas and
  online-IP limits. Counters come from a loopback-only Xray Stats API; users
  over a limit are suspended with credentials kept and resume automatically
  after renewal, cycle reset or the IP cooldown. Add `sb user stats`,
  `reset-usage`, `tick`, `sb xray api-port` and a panel user menu. Usage
  ledgers are included in backups.
- Add VLESS fallbacks (RAW + TLS only, with matching ALPN), inbound sniffing
  and server sockopt flags (`--fallback-dest`, `--fallbacks`, `--sniffing`,
  `--sniff-dest`, `--tcp-fast-open`, `--accept-proxy-protocol`,
  `--sockopt-json`).
- Replace the removed Xray `allowInsecure` with certificate pinning
  (`--pinned-cert-sha256`, `--verify-name`; URI `pcs`/`vcn`) and emit the
  current Reality client field `password`.
- Drop the nonstandard `support-x25519mlkem768` URI parameter.

## 0.1.0-alpha.73

- Treat the native Xray VLESS inbound/outbound objects as the single source of
  truth. `sb node set` and the panel edit transport (RAW, WebSocket, gRPC,
  HTTPUpgrade, XHTTP, mKCP, Hysteria, XDrive), security (none/TLS/Reality),
  client SNI/fingerprint/ALPN, Flow, UDP packet encoding and VLESS Encryption
  (X25519 or ML-KEM-768 via `xray vlessenc`) as one atomic candidate.
- Derive the client outbound from the effective server inbound and reject
  mismatched pairs (Reality public key/SNI/shortId, ML-DSA-65 verify, ECH,
  ALPN, paths, Host, XHTTP mode, Vision constraints) before installation; with
  Xray present the client outbound is also checked by `xray run -test`.
- Export the same profile as VLESS URI, sing-box, mihomo and full Xray client
  configurations. Formats that cannot express a field skip the node with a
  reason instead of emitting a lossy configuration; the dynamic subscription
  serves Xray and mihomo profiles plus a compatibility report.
- Detect UDP listeners for mKCP, Hysteria and XHTTP/H3 when checking ports.

## 0.1.0-alpha.72

- Run Xray and sing-box together: Xray owns VLESS, while sing-box owns all other
  protocols. Validate both candidate configurations before installing, preserve
  unchanged services, and restore both configurations and services on failure.
  New installs default to Xray; existing Xray services retain their engine,
  while legacy sing-box VLESS deployments migrate explicitly.
- Add `sb vps reality DOMAIN [nginx|caddy]` and the VPS panel entry to provision
  OpenList plus VLESS Vision Reality on TCP443, optionally initializing UFW and
  Fail2ban. Official Caddy needs no L4 plugin; both web servers use a loopback
  TLS target with HTTP/2 and TLS1.3. Detach restores direct website HTTPS.
- Keep existing node credentials when adopting VLESS/443, refresh subscriptions,
  reject conflicting listeners and unsafe website transformations, and protect
  the active website entry from ordinary node deletion or engine shutdown.
- Remove persistent automatic backups and obsolete binaries after successful
  operations. Bound file logs to one day with 1 MiB periodic truncation and
  the dedicated journal to 4 MiB. Preserve current data and active website
  configuration; incomplete recovery records expire after 23 hours.
- Stream official archives into their final filesystem, check disk and tmpfs
  memory headroom, omit unused Xray geo databases, use official musl OpenList
  builds on Alpine, and apply a configurable 128 MiB OpenList Go memory target.
- Fix Xray date version parsing, Vision flow and Reality target rendering,
  OpenList version parsing, engine-aware diagnostics and certificate reloads.

## 0.1.0-alpha.71

- Add OpenList installation, updates and Caddy/Nginx website setup to the CLI
  and VPS panel. Verify official release SHA-256 digests, initialize the admin
  before exposure, use a dedicated unprivileged account and loopback listener,
  and restore SQLite, configuration and the previous binary on failed updates.
- Add candidate validation, atomic website edits, graceful reload, HTTPS
  readiness and rollback. Refuse existing domains and conflicting listeners;
  prepare missing Nginx certificates with configured Cloudflare credentials
  and reload after renewal. Detaching removes only the managed site content.
- Include OpenList in status and daily log/cache maintenance, retaining two
  installation recovery records and the current/previous binaries. Ordinary
  installation does not change firewalls or migrate Reality's 443 listener.
- Add Xray management and optional VLESS JSON fields to the interactive panel;
  install Xray configuration atomically only after native validation succeeds.

## 0.1.0-alpha.69

- Clarify the Xray VLESS customisation flow and document 3x-ui style transport
  settings through the protected Xray JSON extension.

## 0.1.0-alpha.68

- Remove the automatic recommended-node creation path from the installer,
  command help, and interactive panel. Node creation now always goes through
  the explicit protocol and parameter flow.
- Add protected Xray inbound/outbound JSON extensions to node creation and
  editing. Xray VLESS can now carry 3x-ui style custom stream, TLS, Reality,
  WebSocket, gRPC, HTTPUpgrade, XHTTP, ALPN, fingerprint, destination,
  server-name, and short-ID settings while the manager retains ownership of
  credentials and listener identity.
- Normalize and validate the new Xray extension fields in state; no test
  scripts, test environments, or test procedures were added.

## 0.1.0-alpha.67

- Add optional Xray-core runtime support using the latest official
  XTLS/Xray-core Release assets. Provide install, update, status, config,
  enable, disable, and update-policy commands while keeping sing-box as the
  default service.
- Verify Xray archives with Release SHA-256 metadata or the official
  `SHA2-256=` checksum format, support amd64, arm64-v8a, and arm32-v7a assets,
  and retain independent version directories and service files.
- Render Xray configuration from the existing state for VMess, ordinary
  Shadowsocks, Trojan, VLESS, SOCKS, HTTP, and mixed nodes. Reject protocols
  and Shadowsocks 2022 methods that Xray cannot provide, preserving sing-box
  for those nodes. No test scripts, test environments, or test procedures were
  added or run.

## 0.1.0-alpha.66

- Add a zero-input recommended node: VLESS Reality with an auto-detected
  public address, a free port (443 first) and the default Reality camouflage
  site, followed directly by the share link and QR code. Available as
  `sb quick --auto [--address HOST] [--port N]`, installer `--quick`, main
  menu key `a`, and wizard option 12. No domain, certificate or Cloudflare
  token is required, and firewalls are not changed.
- Collapse protocol tuning prompts (Shadowsocks method, Hysteria2
  obfuscation/fingerprint/BBR/debug, TUIC congestion control, VLESS Reality
  SNI/handshake, NaiveProxy transport, ShadowTLS strictness, Snell version)
  into one "use recommended values" question; answering `n` keeps every
  existing advanced option. Recommended values follow the existing `sb node add`
  defaults; the ShadowTLS handshake target now defaults to the Reality site.
- Open the panel after `curl | bash` installations by reattaching the
  controlling terminal when available, otherwise print how to open it.
- No state migration, test assets or procedures; Debian/systemd and
  Alpine/OpenRC behavior is unchanged.

## 0.1.0-alpha.65

- Replace the long `sb help` wall with a grouped overview of commands and
  short descriptions. Add `sb help <命令>` and `sb <命令> --help` for the
  matching usage section (node help includes add parameters), plus
  `sb help all` for the complete reference. Help no longer requires root or
  state initialization.
- Suggest the closest command for mistyped commands (for example
  `sb stauts` → `sb status`) and append a `sb help <命令>` hint to
  subcommand usage errors. Exit codes, command behavior, Debian/systemd and
  Alpine/OpenRC support are unchanged; no state migration or test assets.

## 0.1.0-alpha.64

- Add explicit `sb caddy apt` enrollment for standard official stable APT
  Caddy on Debian/Ubuntu systemd. Route manual and daily updates through APT
  while preserving the existing updater schedule and Alpine/OpenRC behavior.
- Verify package origin and SHA256, validate the real website configuration
  with the candidate binary, refuse unrelated package changes, and restore
  the original package on installation or service failure. Unchanged packages
  do not restart Caddy; temporary downloads are removed and logs use the
  existing one-day retention policy.
- Keep standard-package enrollment separate from L4 management and reject
  implicit conversion back to website multiplexing. Document the optional
  state record; no test assets or procedures are introduced.

## 0.1.0-alpha.63

- Include managed Caddy in `sb update` and the existing daily updater, even
  when manager scripts are already current. Reuse the schedule and enable
  flag on systemd and OpenRC; leave unmanaged Caddy and core update policies
  unchanged. Check-only and dry-run operations query without writing state.
- Run the Caddy phase through the installed entry point after self-update.
  Attempt it even if the script stage fails, report partial failure, and keep
  the two stages' rollback boundaries separate.
- Download Caddy candidates before entering the switching transaction under
  the existing manager lock. Failed downloads and unchanged builds no longer
  create snapshots or trigger rollback restarts during daily maintenance.
- Update panel labels and operator documentation. No state migration, tests,
  fixtures, test environments, or test procedures are added.

## 0.1.0-alpha.62

- Shorten main and submenu labels by removing parenthetical descriptions.
  Keep menu numbers and actions unchanged, distinguish data-preserving and
  full removal directly in their labels, and simplify menu-choice prompts.
- Preserve existing input guidance, destructive-action confirmation, and
  Debian/systemd and Alpine/OpenRC behavior. No state migration or test
  assets are introduced.

## 0.1.0-alpha.61

- Refresh the official custom Caddy build on every explicit update, including
  when the core version is unchanged, so plugin and build dependency updates
  are not skipped. Keep the current service and rollback record when the
  downloaded program matches the running binary; refuse automatic downgrades.
- Clarify that update checks query only core releases and that retaining the
  official package does not start another Caddy service. Keep Debian/systemd
  and Alpine/OpenRC support without state migration or test assets.

## 0.1.0-alpha.60

- Make the managed Caddy program parent explicitly traversable by its service
  account, including hosts migrating from older custom binary layouts under a
  restrictive umask. Check candidate execution as the configured systemd
  service user before changing package integration or restarting websites.
- Preserve the existing rollback path and state schema; no test assets or
  procedures are added.

## 0.1.0-alpha.59

- Add explicit Caddy program enrollment, status, candidate-first updates and
  rollback. Integrate Debian/Ubuntu official packages through diversion and
  alternatives; retain separate binaries and OpenRC support on other systems.
- Download custom Caddy builds from the official HTTPS service by default,
  retaining module identities and validating architecture, version, integrity,
  website configuration and running service before completing a switch.
  Journal package/service changes for rollback; keep one prior program version.
- Keep local Caddy compilation opt-in through `--build-caddy`, isolate its Go
  caches, and remove successful build/download workspaces immediately.
- Add scheduled project cache/log maintenance, one-day retention windows,
  bounded file logs and an isolated journal namespace on systemd 245+. Preserve
  state, secrets, certificates, subscriptions, backups and recovery metadata;
  leave legacy shared journals and older systemd host policies intact.
- Add VPS panel entries and documentation for Caddy maintenance and retention.
  No test scripts, fixtures, environments or test procedures are introduced.

## 0.1.0-alpha.58

- Allow Caddy websites using file_server to enroll in shared TLS/443 without
  falsely rejecting an unchanged site: normalize only the candidate Caddyfile
  path that Caddy automatically adds to file_server.hide. Keep all other
  website settings and explicit hidden paths subject to exact comparison,
  native configuration validation and rollback.
- Document the verified Snell v6 limitation in official mihomo v1.19.33.
  No state or credential migration is required.

## 0.1.0-alpha.57

- Explain panel entries in Chinese, name Cloudflare functionality CF Tunnel,
  and group VPS initialization, UFW/Fail2ban, Nginx/Caddy shared 443 and network
  tuning under the VPS and website operations menu.
- Add a Sub-Store guide and first-use workflow covering installation, live
  local-node synchronization, SSH forwarding, collections and client export.
  Explain remote sources, refresh behavior and public-access requirements.
- Display native Surge Snell entries before ancillary exports in single-node
  and batch shares. Retain machine-readable files, skip redundant Snell URI/QR
  display, and explain the sing-box requirement for multi-user nodes. Preserve
  credentials and state schema without migration.
- Add read-only `sb vps systems` and a panel support matrix, distinguishing
  multi-distribution core management from Debian/Ubuntu and Alpine host
  initialization. Correct RPM-family probe/tc dependencies and Arch Sub-Store
  Python packages; retain BusyBox/OpenRC compatibility.
- Show shared public ports in node-creation firewall guidance. Ordinary node
  operations do not change host firewall rules.

## 0.1.0-alpha.56

- Keep sing-box installation and node management as the primary workflow; add
  explicit `sb vps init`, `sb vps status`, a panel entry, and installer
  `--init-vps` for new-host provisioning.
- Install Caddy, UFW and Fail2ban from distribution repositories on
  Debian/Ubuntu systemd and Alpine OpenRC. Open 22/TCP, 80/TCP and 443/TCP+UDP,
  always preserve the current SSH port, and retain existing firewall rules.
- Validate component configuration, protect before-images, and attempt to
  restore configuration/service state on failure. Reuse existing websites and
  SSH jails; reject conflicting web listeners and active firewalld. Reestablish
  Fail2ban actions after UFW applies its rules.
- Keep ordinary installation/upgrades and SSH authentication settings unchanged;
  provisioning is opt-in and cannot be combined with `--no-start`. No tests,
  fixtures, disposable environments or test procedures are added.

## 0.1.0-alpha.55

- Remember external edits when later synchronizing an owned directive in the
  same website file, so detach cannot silently restore over operator changes.
- Consume complete Caddy module listings when checking required modules to
  avoid SIGPIPE failures with large plugin sets under Bash pipefail.

## 0.1.0-alpha.54

- Add `sb mux setup` to detect an existing Nginx/Caddy HTTPS frontend, stage
  and validate website changes, preserve before-images, then activate shared
  TCP/443 with automatic node-route synchronization. Add `sb mux detach` and
  matching panel actions for guarded restoration.
- Keep Caddy's HTTP routes and TLS passthrough, adopting compatible alpha.53
  wrappers. Build a separate Caddy L4 binary when needed with pinned modules,
  Go checksum verification and preservation of existing module identities.
- Integrate Nginx stream with loopback website TLS listeners, PROXY protocol
  for real client addresses, and a local relay that strips that header for
  proxy nodes. Preserve UDP/443 and HTTP/80 listeners. Reject unsupported
  listener layouts, custom stream blocks and conflicting real-IP policies.
- Journal website files and service commands in state transactions, reload
  routes after node changes, and restore on failure. Refuse detach when an
  operator has modified managed files; retain host recovery metadata in
  backups and guard cross-host restore/uninstall.
- Support Debian/systemd and Alpine/OpenRC; Python and Caddy build tools are
  optional dependencies of website integration only. No firewall, SSH or
  Fail2ban rules are changed. No test assets or procedures are added.

## 0.1.0-alpha.53

- Add an explicit `caddy` TCP/SNI backend for sharing an existing website's
  public HTTPS port. Keep node listeners on loopback and export the frontend
  port in shares and subscriptions, without managing Caddy's lifecycle.
- Export TLS passthrough listener wrappers with `sb mux caddy`; unmatched
  connections continue to the existing HTTPS handler. Report the actual Caddy
  service in status and diagnostics on systemd/OpenRC.
- Preserve existing sing-box/Nginx defaults and schema-v2 states. Caddy requires
  a separately installed L4 module and explicit configuration/reload after
  route changes. No test assets, environments or procedures are added.

## 0.1.0-alpha.52

- Prepare Cloudflare DNS-only A/AAAA records and DNS-01 certificates when
  adding an enabled TLS node without a usable certificate, in both the wizard
  and CLI. Reuse the saved API Token, email, matching records and certificates.
- Resolve the domain's active zone, compare normalized IPv6 addresses, and
  refuse conflicting addresses, proxied records and CNAME/NS delegations.
- Journal DNS creations before API writes and clean up only unchanged records
  created by the failed transaction; report remote cleanup failures separately
  while preserving local rollback. Keep certificate-only issuance available.
- Retain Debian/systemd and Alpine/BusyBox/OpenRC support without new runtime
  dependencies. No schema migration or test assets/procedures are added.

## 0.1.0-alpha.51

- Allow every supported protocol to carry validated sing-box inbound and
  outbound extension JSON, including fields added by newer core releases.
- Preserve those extensions in node templates and apply them to generated
  server and client configurations while keeping manager-owned credentials and
  listener identity authoritative.
- Raise the verified offline fallback core to sing-box 1.14.4.

## 0.1.0-alpha.50

- Reduce the README to a two-step guide: install first, then use `sb`.
- Use one installation entry point for supported systemd/OpenRC systems and
  keep Alpine's bootstrap dependency note concise.
- Move detailed protocol and operational guidance to the existing `docs/`
  pages. Static checks only; no test scripts or procedures were added.

## 0.1.0-alpha.49

- Remove the legacy Snell credential-recovery compatibility path at the
  operator's request; old nodes can be rebuilt manually.
- Keep the current migration rule explicit: newly created Snell nodes carry
  revision 1 credentials, and routine manager updates do not rotate them.
- Document that only an explicit credential rotation invalidates a current
  Snell client. Static checks only; no test scripts or procedures were added.

## 0.1.0-alpha.47

- Make the original complete node wizard the default main-menu entry again;
  `sb quick` now opens the same wizard as a compatibility alias.
- Remove the separate quick-creation implementation and its duplicate option
  flow, reducing the number of ways to add a node without removing protocol,
  certificate or import features.
- Synchronize the user guide and architecture notes. Static checks only; no
  test scripts or procedures were added.

## 0.1.0-alpha.46

- Shorten the common panel wording for the main menu, node selection,
  certificate flow, quick creation, updates and TCP/443 sharing. Keep advanced
  settings available only when requested.
- Preserve all existing commands and behavior; this release only simplifies
  operator-facing text. Static checks only; no test scripts or procedures were
  added.

## 0.1.0-alpha.45

- Add one-step multi-node TCP/443 setup from the panel and `sb mux auto`, with
  automatic SNI route/backend allocation and one transactional enable.
- Refuse a frontend bind when Caddy, Nginx, or another non-manager service owns
  the public port; existing websites are never stopped, reloaded or rewritten.
- Document the batch workflow and safe external L4 forwarding path. Static
  checks only; no test scripts or procedures were added.

## 0.1.0-alpha.44

- Expand the quick node wizard with an explicit protocol advanced-settings
  step. Hysteria2 now exposes Salamander/Gecko, packet sizes, BBR profile,
  Chrome QUIC fingerprint, Brutal debug and Realm; other quick protocols expose
  their supported encryption, security, congestion and Snell version options.
- Make certificate protocols clearly accept a new domain for reuse or issuance
  inside the same flow; keep the full protocol wizard available with `a`.
- Synchronize quick-start documentation. Static checks only; no test scripts or
  procedures were added.

## 0.1.0-alpha.43

- Add a sing-box-native TCP/SNI frontend using scoped TLS sniffing, fixed
  loopback routes and a final reject for unknown traffic. No extra binary,
  package or daemon is needed; backend TLS and certificate verification remain.
- Default new mux configurations to sing-box while preserving existing Nginx
  routes and explicit backend choices. Add CLI/panel backend switching within
  the existing candidate validation and rollback transaction.
- Reuse public-port exports, live subscriptions, loopback traffic accounting,
  restore and disable behavior. Make status, health, logs and repair aware of
  the selected backend and extend port reservations to local service listeners.
- Document Alpine resource expectations, migration and TCP-only scope.
  Only static checks were performed; no test scripts or procedures were added.

## 0.1.0-alpha.42

- Unify Enter as back across menu choices, certificate and resource selectors,
  protocol options, creation confirmation, and client export modes. Empty new
  IDs, member selections and certificate domains can leave the current action.
- Return from result pages to the main menu on Enter; require `r` to remain
  in the current menu. Propagate this return through nested worker processes.
- Keep the main menu waiting on Enter, including installations without nodes,
  and require explicit selection for node creation or panel exit.
- Preserve valid field defaults after invalid edits and synchronize navigation
  documentation. Static checks only; no test scripts or procedures added.

## 0.1.0-alpha.41

- Make Enter return from node selection instead of selecting the first node,
  preventing repeated navigation in node management and repeated share/export
  actions when pressing Enter. Manual node-ID entry also returns when empty.
- Clarify the node-selection prompt and document the navigation behavior.
  Validation is limited to static checks; no test scripts or procedures added.

## 0.1.0-alpha.40

- Enable daily manager-script updates by default on first upgrade and fresh
  installs; preserve explicit opt-outs and a per-server staggered local time.
- Add systemd timer and OpenRC/dcron scheduling, panel controls, status, manual
  runs, protected attempt records and two rotating logs. Failed scheduled
  attempts retry the next day; update/uninstall operations share a lock.
- Reconcile scheduling across installation, restore and uninstall, and retain
  --no-start behavior. Alpine installs dcron when the default scheduler needs it.
- Fix --keep-core entering the core download path; manager updates retain the
  installed sing-box binary. Bound source archive download time.
- Update state and operator documentation. Only static checks were performed;
  no test scripts, environments or procedures were added.

## 0.1.0-alpha.39

- Add `sb quick` and a guided node-creation path with protocol presets,
  suggested addresses/ports, and an editable summary before creation.
- Issue or renew certificates inside the node workflow, reusing saved DNS
  credentials and preserving cancellation/failure handling in separate workers.
- Deliver links and available QR codes immediately after creation; keep a
  completion page for import, subscription, node management and firewall access.
- Export complete per-user sing-box profiles alongside outbound fragments,
  retaining both ShadowTLS outbounds and publishing validated files atomically.
- Keep advanced protocol options available and reject creation in dry-run mode.
  No test scripts, environments or procedures are added; checks are static only.

## 0.1.0-alpha.38

- Rotate the actual Snell PSK for single-user credentials and persist multi-user
  authentication after users are disabled or deleted; never fall back to PSK-only
  authentication based on the enabled-user count.
- Compose ShadowTLS v3 with an authenticated Shadowsocks 2022 inner inbound,
  independent per-user inner keys, loopback binding, and matching client detours.
  Export plugin-aware SS links and include both outbounds in profiles and feeds.
- Upgrade legacy protocol credentials inside the existing snapshot/rollback
  transaction, including backup restore and live subscription publication.
  Legacy Snell PSKs rotate once; affected clients must re-import credentials.
- Update protocol security and state documentation. No test infrastructure or
  procedures are added; validation for this change is limited to static review.

## 0.1.0-alpha.37

- Remove the development test suite, fixtures, test-host instructions,
  acceptance records, and tested-core release metadata.
- Remove test-only installation paths, fake component installation, root-check
  bypasses, and filesystem/setup fault injection switches. Preserve production
  diagnostics, configuration validation, and transactional rollback.
- Record the policy against adding test scripts, environments, or procedures.
- Document protocol security boundaries, incomplete ShadowTLS composition,
  Snell PSK rotation/revocation limitations, and plaintext proxy/Realm risks.
  These protocol limitations remain unresolved by this cleanup.

## 0.1.0-alpha.36

- Preserve explicit AnyTLS certificate verification through Sub-Store V2Ray
  URI conversion with `allowInsecure=0` alongside `insecure=0`; explicitly
  export `tls.insecure=false` in sing-box profiles.
- Document how Sub-Store collection quick settings can override secure source
  links, and how to restore source verification before refreshing v2rayN.

## 0.1.0-alpha.35

- Migrate repository, installation and update URLs to ridd1e1337 on GitHub.

## 0.1.0-alpha.34

- Add opt-in live subscriptions with stable token URLs, finite or revocable
  non-expiring access, ID-based revocation, and optional HTTPS entry URLs.
  Existing snapshot subscriptions retain their original behavior.
- Publish one atomic live generation after successful state transactions;
  node/user changes and credential rotation update both sing-box profiles and
  Sub-Store links. Publication failure rolls back the state transaction.
- Change Sub-Store node synchronization to a reusable live source, and add
  remote source registration, checks, removal, and automatic collection
  membership. Preserve source processors and collection order/settings;
  failed registration restores previous definitions where the API is available.
- Add panel controls for remote sources and live subscription creation/status/
  revocation. Bypass source caching so client subscription refreshes retrieve
  current nodes; Sub-Store is only required on the aggregation server.

## 0.1.0-alpha.33

- Keep panel pages open after actions, cancellations, and failures; preserve
  the selected node and return one submenu level at a time. Validate menu
  choices, support q to cancel ordinary input, and exit cleanly on EOF.
- Run panel actions in fresh Bash workers so backend failures stop execution
  without terminating the menu. Reload after manager updates, exit after
  completed uninstall, and preserve global execution/color options.
- Add numbered selectors for quota groups, members, interfaces, Tunnel routes,
  and compatible benchmark records, with readable operation summaries.
- Retain existing node/group/route/settings values and Sub-Store ports during
  edits; allow clearing optional metadata and route paths. Suggest available
  proxy ports and listener-aware client addresses.

## 0.1.0-alpha.32

- Add bounded iperf3 throughput tests, protected history, and comparison of
  runs with matching endpoints, direction, duration, and stream count.
- Add authenticated SOCKS5, HTTP, and mixed nodes with loopback defaults,
  multi-user credentials, exports, templates, and panel controls. Block dynamic
  SOCKS UDP forwarding when port-based traffic policies are enabled so it
  cannot bypass node or shared quotas.
- Add node expiry/renewal with scheduled suspension, preserved credentials,
  and deduplicated expiry notifications.
- Add shared node quotas with independent billing cycles, nftables enforcement,
  retained group usage, backups, and threshold alerts.
- Add optional tc HTB/fq_codel shaping for direct-node downstream traffic on
  one selected interface, with queue ownership checks and restore support.
- Add locally managed Cloudflare credentials and multi-host/path ingress
  routes validated by Cloudflared before service activation.
- Add native Sub-Store frontend/backend installation with verified Release
  digests, systemd/OpenRC services, node synchronization, transactional updates,
  dedicated backups, and integration with full manager backups.

## 0.1.0-alpha.31

- Add bandwidth/RTT-based TCP buffer planning and tuning with memory/cgroup
  caps, readback verification, protected backups, retryable rollback, restore,
  conflict reporting, CLI JSON/dry-run output, and panel controls.
- Add bounded IPv4/IPv6 latency, packet-loss, and RTT-jitter diagnostics using
  local iputils/BusyBox ping, with JSON output and a panel entry.
- Keep TCP tuning independent of BBR and Hysteria2 UDP settings; restore its
  original values before uninstalling. Support Alpine/BusyBox/OpenRC alongside
  Debian/systemd without changing proxy state or installing another kernel.

## 0.1.0-alpha.30

- Export single-user Snell v5 to Surge, mihomo, sing-box, and Sub-Store, and
  make v5 the compatibility-first default for newly created nodes.
- Export single-user Snell v6 to supported Surge Beta/TestFlight and sing-box
  clients while clearly excluding unsupported mihomo targets.
- Print copyable Sub-Store single-node entries and serve a dedicated mixed
  Sub-Store subscription format instead of relying on unsupported `snell://`
  parsing.
- Add a real local Snell end-to-end handshake to `sb probe` and print the
  required Surge Beta/TestFlight version and cloud TCP-port reminder for v6.
- Fix manager self-updates started from an installer-launched interactive panel
  failing against the setup lock inherited from their own parent installer.

- Add `sb update --check` and `sb update` for self-updating the manager while
  preserving nodes, secrets, certificates, backups, and the current core.
- Make repeated installs reuse the existing core by default when the requested
  version is unchanged, and add the internal `--keep-core` upgrade path.
- Record the immutable source commit and repository during bootstrap so update
  checks are reproducible.

- Fix Alpine/BusyBox bootstrap installs exiting while resolving the latest
  commit because `grep|head` could trigger a SIGPIPE under `pipefail`.
- Fix Alpine/OpenRC services failing to bind port 443 on VPS/container kernels
  that expose file capabilities but do not apply them to unprivileged users.
- Fix Alpine status checks missing listeners whose `ss -p` process name is the
  gcompat dynamic loader (`ld-musl`/`ld-linux`).

- Resolve the default sing-box version from the newest non-draft GitHub
  Release at install/update time; use the verified `1.14.0-rc.4` asset map
  only when the Release API is unavailable.
- Make Alpine installation default to a disk-friendly `minimal` dependency
  profile; defer Python, nftables, kmod, dcron, Nginx, and other optional
  components until the corresponding feature is used.
- Stop downloading Cloudflared during normal installation. Add explicit
  `sb cloudflared install|status` commands and retain existing Tunnel
  installations across upgrades.
- Bound cached core and program-upgrade backups and add free-space checks before
  large core downloads.
- Add the complete Go `sb-manager-web` project development specification, including repository boundaries, CLI integration, Web API, Agent enrollment, security, deployment and phased milestones.
- Start the independent Go `sb-manager-web` repository with SQLite storage, embedded WebUI, local/remote task APIs, Agent enrollment, and systemd/OpenRC deployment.
- Make the default installation and `sb core update` resolve the newest non-draft GitHub sing-box Release (including prereleases); retain `--core-version` for reproducible pinning.
- Add one-click BBR enable/status/restore commands and panel controls with transactional sysctl backup and rollback.
- Add one-click Hysteria2 UDP buffer tuning (`rmem_max`/`wmem_max` 16 MiB) with panel/CLI status, backup, restore, and rollback.
- Raise the default sing-box core from 1.14.0-rc.1 to 1.14.0-rc.2 so new Snell v6 nodes work immediately after installation.
- Add sing-box 1.14 Hysteria2 Gecko obfuscation with configurable packet sizes and the Chrome QUIC fingerprint switch.
- Add `sb core schema [FILE]` and an interactive panel action for exporting the schema generated by the installed 1.14 core.
- Add 1.14 optimistic DNS caching and per-query DNS timeout settings with CLI/panel controls and 1.13-safe rendering.
- Expose Hysteria2 1.14 BBR profiles and Brutal debug logging in the node wizard, templates, and client exports.
- Add a loopback-safe `sb api cli` wrapper and a corresponding API/Dashboard panel menu.
- Add 1.14 TUN DNS mode/address controls to client exports and the interactive panel, while retaining 1.13-safe defaults.
- Add `sb core capabilities [--json]` and a panel view of sing-box build tags and compiled 1.14 feature support.
- Document the complete 1.14 feature coverage matrix and the separate-model boundary for Realm/VPN/desktop-only features.
- Add Snell v6 traffic-shaping mode with v5 compatibility selection, version-aware exports, migration defaults, and panel/CLI controls.
- Add Hysteria Realm rendezvous service with protected token storage, TLS/loopback configuration, Hysteria2 node linkage, NAT traversal options, panel controls.

## 0.1.0-alpha.27

- Standardize script-facing global CLI options (`--json`, `--yes`, `--dry-run`, `--quiet`, `--no-color`) and usage-error exit code 2.
- Add `sb config validate|diff` with redacted candidate previews and dry-run support for node and traffic policy edits.
- Add non-secret node templates plus atomic tag/region batch enable/disable operations.
- Add resource metrics (disk, inode, memory, load, file descriptors, Fail2ban bans, service restarts) and feed threshold/security changes into the existing notification channel.
- Add certificate-renewal failure notifications and `sb doctor --repair-safe` / `sb repair --safe` low-risk recovery.

## 0.1.0-alpha.26

- Add a unified `sb status` dashboard and machine-readable `sb status --json` output covering services, nodes, traffic, certificates, firewall, notifications, and health issues.
- Add protected Telegram, WeCom, and generic Webhook notifications with deduplicated traffic quota thresholds and periodic health-change alerts.
- Add SSH listener discovery, UFW change preview/safe setup, and automatic allowance of detected SSH ports alongside web and protocol ports.
- Add node metadata (remark, region, purpose, line, tags) with CLI/panel editing and tag/region filtering.
- Add optional systemd/OpenRC periodic health checks with certificate expiry, listener, service, firewall, Fail2ban, and nftables diagnostics.

## 0.1.0-alpha.25

- Add explicit firewall-panel and CLI setup for Fail2ban SSH protection (180-second window, five failures, permanent bans) and UFW installation/enablement with TCP 22, 80, 443, and active protocol ports allowed.
- Snapshot existing iptables/UFW status and Fail2ban configuration before setup, with idempotent component status reporting and Debian/RPM/Alpine/OpenRC package-manager coverage.

## 0.1.0-alpha.24

- Add node-level upload/download accounting, UTC monthly total/download quotas, and directional nftables rate ceilings without taking over the host's `tc` qdisc.
- Persist traffic policy in normalized schema-v2 node state and accumulated usage in a protected journal, with transactional rollback, backup/restore, systemd/OpenRC boot recovery, periodic checkpoints, diagnostics, CLI, and panel integration.

## 0.1.0-alpha.23

- Extend Nginx Stream SNI multiplexing to Alpine/OpenRC with `apk` dependency installation, supervised foreground service output, persistent low-port capability handling, and OpenRC diagnostics/rollback/uninstall coverage.

## 0.1.0-alpha.22

- Include the setup-time Snell renderer load fix.

## 0.1.0-alpha.21

- Make sing-box 1.14.0-rc.1 the primary core and resolve latest core updates from the newest official release, including prereleases.
- Add explicit firewall/port management commands for protocol port inspection, UFW allow rules, and backed-up INPUT deny cleanup.

## 0.1.0-alpha.20

- Include the final Snell preview-core fixes in the published release.

## 0.1.0-alpha.19

- Generate random persistent Naive usernames for new users and credential rotations while preserving existing usernames until rotation.
- Add Snell v5 node provisioning with per-node PSK, per-user userkeys, optional HTTP obfuscation, client exports, and 1.14+ core gating.

## 0.1.0-alpha.18

- Default AnyTLS client exports and share links to Chrome uTLS fingerprint (`chrome`).
- Default new Shadowsocks 2022 nodes to `2022-blake3-aes-256-gcm` in both the panel and CLI.

## 0.1.0-alpha.17

- Fix Naive inbound authentication to use each user's protocol username instead of the display name, matching generated `naive+https://` links and client outbounds.

## 0.1.0-alpha.16

- Default VLESS Reality SNI and handshake target to `www.apple.com` while retaining custom domain prompts and CLI values.

## 0.1.0-alpha.15

- Use the numbered node selector for the panel's share-link and client-export action, with an explicit all-nodes option.
- Document certificate reuse separately from listener-port reuse and clarify the direct TCP/UDP and Nginx Stream constraints.

## 0.1.0-alpha.14

- Keep Reality SNI and ShadowTLS handshake targets separate from the client endpoint: omitted endpoints now use the detected public IPv4.

## 0.1.0-alpha.13

- Apply the selected outbound IP strategy to both server direct outbounds and exported client configurations.

## 0.1.0-alpha.12

- Prefer a node's configured domain as the default client address; address-only nodes now default to the detected public IPv4.
- Replace manual node-ID hunting in the panel with numbered node selection while retaining manual ID entry.
- Add global client outbound IP strategies: IPv4 preferred, IPv6 preferred, and IPv4 only.

## 0.1.0-alpha.11

- Show valid issued certificates as numbered choices when adding AnyTLS, Hysteria2, Trojan, TUIC, VLESS TLS, and NaiveProxy nodes.
- Default to the first available certificate while retaining manual domain entry and a cancel option.
- Ask for the VLESS security mode before requesting a TLS certificate or Reality SNI.

## 0.1.0-alpha.10

- Use the managed ACME home/config/certificate directories for issue, install, and renewal operations instead of silently falling back to `/root/.acme.sh`.
- Migrate existing root-owned acme.sh domain material and account metadata during upgrade, while keeping Cloudflare credentials in the sb-manager secret file.
- Treat acme.sh's exit code 2 for an in-window renewal skip as an idempotent issue operation.

## 0.1.0-alpha.9

- Fix an ACME deployment deadlock caused by the reload hook re-entering `state_init` while certificate issuance held the manager lock.
- Fix strict-shell expansion in `cert hook` and `cert inspect`, and add bounded issue/install/cron timeouts with transactional rollback.

## 0.1.0-alpha.8

- Add optional Debian/systemd Nginx Stream SNI passthrough for sharing one public TCP port across AnyTLS, Trojan, VLESS TLS/Reality, Naive TCP, and ShadowTLS v3.
- Move routed sing-box listeners to unique loopback backends while preserving their direct ports for lossless disable/rollback and publishing the mux port in links and client exports.
- Add CLI/panel management, strict SNI/route validation, unknown-SNI rejection, systemd sandboxing, diagnostics, backup compatibility, and transactional activation rollback.

## 0.1.0-alpha.7

- Add Trojan TLS, TUIC, VLESS TLS/Reality, NaiveProxy, and ShadowTLS v3 protocol modules with per-user credentials and validated client exports.
- Add schema-v2 state migration, transactional rollback across state/config/secrets/certificates/subscriptions, hardened restore checks, and optional age-encrypted backups.
- Add loopback-only expiring subscriptions, gated sing-box 1.14 API/Dashboard support, complete mixed/TUN exports, public-address source tracking, and `sb probe` network diagnostics.
- Pin remote bootstrap installs to an explicit immutable ref and add release provenance, checksum, and optional GPG signature artifacts.

## 0.1.0-alpha.6

- Retry all core download failures with bounded backoff instead of relying on curl's limited default retry classes.
- Stop immediately after a failed or empty download and remove partial files before checksum or extraction steps.
- Validate GitHub Release API responses and propagate lookup failures without silently converting `latest` into an invalid version.

## 0.1.0-alpha.5

- Allow `AF_NETLINK` in the hardened systemd address-family policy so sing-box can subscribe to Linux route updates during startup.
- Add a real transient systemd startup preflight using the rendered sing-box configuration; the previous `version` check could not detect route-monitor failures.
- Extend `sb doctor` with an explicit AF_NETLINK policy check and extend `sb repair` with the real startup preflight.

## 0.1.0-alpha.4

- Fix systemd `203/EXEC` / `Permission denied` failures caused by stale sing-box file capabilities left by an OpenRC-style installation or migration.
- Make sing-box capability handling backend-specific: systemd receives `CAP_NET_BIND_SERVICE` only through the unit, while OpenRC keeps the minimal file capability.
- Add a transient systemd sandbox preflight before starting the permanent service, using the same critical user, capability and hardening properties.
- Stop an existing restart loop before replacing service definitions and limit repeated systemd startup failures to five attempts per minute.
- Extend `sb doctor` and `sb repair` to detect, explain and safely repair file-capability, path-permission, mount and systemd sandbox execution problems.
- Ensure core download, update, switch and rollback all normalize executable permissions and capabilities for the active service backend.

## 0.1.0-alpha.3

- Add Alpine Linux 3.21-3.24 support with the native OpenRC service manager and `apk` dependency installation, including `gcompat` for the official sing-box Linux core.
- Add a systemd/OpenRC service abstraction for start, stop, enable, status, logs, repair, Tunnel management, and uninstall.
- Add OpenRC supervised services for sing-box and cloudflared, plus `dcron` periodic jobs for core updates, ACME renewal, and Quick Tunnel refresh.
- Keep sing-box unprivileged on OpenRC by applying only `cap_net_bind_service` to installed cores for low-port listeners.
- Add portable account/group, DNS lookup, and certificate-expiry helpers for musl/BusyBox environments.

## 0.1.0-alpha.2

- Fix first installation requiring a second run: download progress logs no longer contaminate the binary path captured by command substitution.
- Validate generated sing-box/cloudflared symlink targets before installation continues.
- Repair non-traversable core directories so the low-privilege `sbmanager` account can execute the cores.
- Treat an inactive sing-box service as normal when no nodes are enabled; the first enabled node starts it automatically.
- Fix `sb doctor` exiting at its first warning/failure under `set -e`, and add detailed permission/service diagnostics plus `--repair`.
- Add interactive normal and full-uninstall options, plus `--yes` automation.

## 0.1.0-alpha.1

Initial alpha release.

- State-driven sing-box configuration generation
- VMess-WS with Cloudflare Tunnel
- Shadowsocks 2022
- AnyTLS
- Hysteria2
- acme.sh Cloudflare DNS-01 certificate management
- Core update and rollback
- Interactive `sb` panel and CLI
- Backup, restore, export, logs, and diagnostics
