# Simple-Box

专为追求系统整洁、网络安全与纯净架构的个人 VPS 用户设计。避免防火墙滥开、内置未知二进制、明文 HTTP 暴露与多核心混合部署等隐患，全代码标准 Bash，透明可审计。

---

### 🖥️ 运行环境

* 系统：Ubuntu 24.04+ 或 Debian 12+（官方仓库内置 Caddy，无需任何第三方源）
* 硬件：x86_64 或 aarch64 处理器 + 256MB 及以上内存
* 网络：IPv4 公网地址（双栈 VPS 仅在 IPv4 上提供服务；不支持纯 IPv6 VPS）
* 客户端：Mihomo (Clash.Meta) 内核 $\ge$ v1.19.32，以完整支持 TUN 模式的 mips 用户态协议栈

---

### 🚀 一键安装

以 root 权限运行以下命令：

```bash
curl -fsSL https://raw.githubusercontent.com/comegome/Simple-Box/main/simple-box.sh -o /tmp/simple-box.sh && sudo bash /tmp/simple-box.sh
```

---

### ⌨️ 快捷指令

安装成功后，随时在终端任意目录下输入 `simbo` 即可打开控制台：

```bash
simbo
```

---

### 🛠️ 核心特性

* 支持 VLESS-Reality / Hysteria2 双协议节点
* 协议集合在**安装期**一次定死（两个都装 / 只 Reality / 只 Hy2），运行期没有开关位；要改集合重跑安装即可，凭证默认沿用
* **多出口（链式落地）**：入口机保留直连节点，可同时挂最多 5 个 Hysteria2 / SS-2022 落地；所有落地**共用主入站 443/8443**，靠入站里的 per-user 凭据 + `auth_user` 路由区分，不再为每个落地单独开端口
* 安装时自动探测本机已有站点，默认用它做伪装域名，并复用其证书（无需再申请）
* 使用 sing-box 单内核驱动，支持内核在线升级（新装与手动升级均跟随官方最新）
* 纯 IPv4 架构：不读也不改系统的 IPv6 配置，双栈 VPS 上安装同样干净
* 安装时写入统一的网络基线（fq + BBR + TCP 缓冲/慢启动等 9 项），只覆盖服务商 sysctl 的同名键、不改写对方文件；卸载只删自己的文件
* 支持 IP 自签或 Cloudflare 托管域名（证书通过 acme.sh + DNS-01 自动申请与续期）
* 提供高度隐私保护的 Clash / Mihomo 托管配置及纯节点列表
* 支持自定义所有节点的统一名称前缀、中转节点后缀
* 所有端口（直连入口、订阅端口）均可在菜单中修改
* **连接地址是安装期常量 `CONNECT_HOST`**：写进 `env.conf`，订阅与节点列表一律用它（默认取安装时探测到的公网 IP）。渲染期不再做「域名优先 / 现场解析」，所以订阅里的地址不会随 DNS 变动而漂移；`HY_DOMAIN` 只作为 Hy2 的 SNI 与证书身份
* 支持修改重置订阅地址的链接（旧链接立即作废）

---

### 📖 详细指南

<details>
<summary>📖 Cloudflare 域名解析与 API Token 申请指南（点击展开）</summary>

#### 步骤 1：在 Cloudflare 添加 A 记录
1. 登录 [Cloudflare 控制台](https://dash.cloudflare.com/)，进入你的域名；
2. 左侧菜单 DNS → 记录 (Records) → 添加记录 (Add record)；
3. 填写：
   * 类型 (Type)：`A`
   * 名称 (Name)：二级前缀（例如 `node`、`o2`，根域用 `@`）
   * IPv4 地址：这台 VPS 的公网 IPv4
   * 代理状态 (Proxy status)：必须为“仅限 DNS”（灰色云朵）。开启小黄云 CDN 会阻断 UDP，Hysteria2 将完全无法连接。
4. 点击保存 (Save)。

#### 步骤 2：生成专属 API Token
1. Cloudflare 右上角头像 → 配置文件 (Profile)；
2. 左侧 API 令牌 (API Tokens) → 创建令牌 (Create Token)；
3. 找到模板“编辑区域 DNS (Edit zone DNS)”，点击“使用模板 (Use template)”；
4. 配置：
   * 令牌名称：任意（如 `simple-box-cert`）
   * 区域资源 (Zone Resources)：包括 (Include) → 特定区域 (Specific zone) → 选中目标域名
   * 其余保持默认
5. 底部点击“继续以显示摘要” → 创建令牌；
6. 复制生成的 Token（仅展示一次，妥善保存）。

#### 步骤 3：在 VPS 终端填入
安装时输入 Hysteria2 域名后，按提示粘贴 Token。脚本走 **DNS-01** 验证（不占用 80 端口），自动签发 ECC 证书并注册续期钩子——续期后自动同步到 sing-box 并重启服务。
</details>

<details>
<summary>🖥️ 控制台菜单与常用配置项速查表（点击展开）</summary>

#### 控制台主界面

```text
====================================================
                 Simple-Box 控制台
====================================================
 操作系统: Ubuntu 24.04.5 LTS (amd64)
 公网地址: 203.0.113.10
 TLS 证书: 域名证书 (node.example.com)
 TCP 加速: BBR
 证书管理: 运行中 (Caddy v2.6.2)
 代理服务: 运行中 (sing-box v1.14.4)
----------------------------------------------------
 入站 Reality        [已启用]  TCP 443   www.icloud.com
 入站 Hysteria2      [已启用]  UDP 8443  node.example.com
 出站 Relay          [已停用]
----------------------------------------------------
 订阅: https://node.example.com:8444/<token>/config.yaml
----------------------------------------------------
 1. 原始订阅信息          （直连 + 中转链接，含 Mihomo 片段）
 2. 出站管理              （多出口：查看 / 新增 / 编辑 / 删除）
 3. 订阅地址配置          （重置订阅 / 前缀 / 自有域名直连）
 4. sing-box 内核管理     （重启 / 更新 / 日志）
 5. 脚本升级
 6. 脚本卸载
 7. 伪装站点              （生成静态站并作为 Reality 回落）
 0. 退出控制台
====================================================
```

#### 菜单 5：脚本升级 / 重装（三个子项）

```
 1. 更新脚本（按最新 SHA 拉取；可选立即重渲染）
 2. 仅重渲染配置与订阅（不联网、不走安装向导）
 3. 完整重装向导（默认沿用凭据）
```

**1 更新脚本**：先调 GitHub API 取 `main` 的最新 commit SHA，再按 `<sha>/simple-box.sh` 这个不可变路径拉取。不直接拉 `raw/main`——CDN 会忽略客户端的 `Cache-Control`，query string 也不保证穿透旧缓存，刚 push 完可能拿到旧内容并把脚本静默降级。只有 API 不可用或限流时才回退 `raw/main`，并明确提示。

换完脚本会问「是否立即用新脚本重渲染」：选是则用**磁盘上的新脚本起新进程**执行 `regen`；当前进程内存里是旧 `render_py`，直接调用等于没换。选否则只换文件、产物仍是旧版，可稍后选 2。

**2 仅重渲染**：不联网、不走安装向导，重新执行 `render_set` + `render_and_reload`。用于改完 `env.conf` / 站点后让四份产物重新生成。

**3 完整重装**：走安装向导，重走协议集合、端口、证书、站点翻转；凭据默认沿用。能选 2 解决的就不要用 3。

重渲染的验收标准是**四份产物逐字节不变**，不是「服务起来了」：

```bash
sudo md5sum /etc/sing-box/config.json \
  /etc/sing-box/web/<token>/provider.yaml \
  /etc/sing-box/web/<token>/links.txt \
  /etc/sing-box/web/<token>/config.yaml
```

子项 2 会在重渲染前把四份产物备份到 `/etc/sing-box/backup/regen-<时间戳>/`（700，含凭据），重渲染后只报告**哪些文件变了**（前后 md5 前 8 位）与备份路径——**不打印内容或 diff**，因为日志里会带私钥、Hy2 密码与订阅 token。任何一份变了，去备份里看差异，再决定是否接受。

#### 协议集合：安装期决定，运行期没有开关

安装向导第一问就是「装哪些协议」：

```
 1. Reality + Hysteria2
 2. 只装 Reality
 3. 只装 Hysteria2
```

* 选择结果写进 `env.conf` 的 `PROTO_SET`，`config.json`、订阅、面板状态全部由它派生
* 运行期没有任何入口能改集合（没有停用/启用菜单，也没有 `VL_ENABLE` 之类的开关位）——要增删协议就重跑安装，凭证默认沿用，客户端订阅不用改
* 面板里不在集合内的协议显示 `[未安装]`；在集合内但配置缺 inbound 显示 `[配置缺失]`（说明渲染失败，需要重装）

#### 菜单 2：出站管理

```
=================== 出站管理 ===================
   #  协议        落点                        入口(共享)      标签
   1  Hysteria2   isif.example.com:8443      TCP 443/UDP 8443  ISIF
   2  Hysteria2   sl.example.com:8443        TCP 443/UDP 8443  SL
------------------------------------------------
 1. 查看出站详情
 2. 新增出口
 3. 编辑出口
 4. 删除出口
 0. 返回主菜单
================================================
```

* 一个「出口」= 入站里多一个 `exit<n>` 用户 + 一条 `auth_user` 路由规则 + 一个 `exit<n>-out` 出站 + 订阅里带后缀的节点（Hy2 有 TCP/UDP 两条，SS-2022 只有 TCP 一条）
* **不再有「每槽入口端口」**：所有出口都走主入站的 443（Reality）与 8443（Hy2），客户端用「主端口 + 该槽自己的 uuid/密码」接入；env 里统一为 `EXIT<n>_TYPE/METHOD/SERVER/PORT/PASS/SNI/SKIP_CERT/LABEL/VL_UUID/HY_PW`，槽 1 与其余槽完全同构
* 当前上限 **5 个出口**（槽 1–5，`EXIT_SLOTS_MAX`）；出口协议支持 **Hysteria2**（`TYPE=hy2`，默认）和 **SS-2022**（`TYPE=ss2022`，`METHOD=2022-blake3-aes-128-gcm`）。同一槽只选一种协议；UDP 正常的入口优先 Hy2，UDP 受限的入口用 SS-2022
* 完整的加/删/验收步骤见下方 [🔗 多出口（链式落地）完整配置步骤](#多出口链式落地完整配置步骤)

#### 菜单 3：订阅地址配置

```
 1. 重置并更新 Clash 订阅地址参数   （换 token / 换端口，旧链接立即作废）
 2. 重置并更新节点名称前缀
 3. 自有域名直连设置（可选）        （DIRECT_SUFFIXES，写进 rules 顶部）
 0. 返回主菜单
```

#### 菜单 4：sing-box 内核管理

```
 1. 重启 / 启动 sing-box 服务
 2. 检查并更新 sing-box 内核（升级到官方最新）
 3. 查看实时运行日志
 0. 返回主菜单
```

选项 2 按 GitHub API 返回的 asset `digest` 逐字节校验安装包：哈希对不上就中止，现有内核不动；校验通过但新内核解析不了现有配置时，自动回滚到带 `755` 权限的旧二进制。

新装节点走安装流程时直接跟随官方 latest；GitHub API 不可用时用内置兜底版本 `SINGBOX_FALLBACK_TAG`（当前 v1.14.10）。

#### 菜单 7：伪装站点

为 Reality 生成一个「自己域名 + 本机真站点 + 真证书」的回落，替代借用 `www.icloud.com` 这类外部 SNI。站点由 `camo/camo-site.py` 生成：纯静态、无 JS、无外部字体、无图片、CSS 内联、全站 `noindex`，页面之间只用相对链接。

```
 1. 生成 / 重建站点      （选域名 → 选内容源 → 选版式）
 2. 删除站点
 0. 返回主菜单
```

* **内容源**：ESO（天文）/ Wikimedia（开放知识）/ W3C（Web 标准）/ BHL（自然史）。一个站只用一个源，题材与来源一致；站名、版式、文章子集由「域名」派生，不同机器不会撞成同一份。
* **证书**：优先复用本机已有证书（`/etc/sing-box/cert` 或 `/etc/ssl/<域名>`）；没有就询问 Cloudflare Token 走 DNS-01 现签一张，写 `/etc/ssl/<域名>`，**不会覆盖 Hy2 的证书**。
* **证书实例分家**：内容域证书用独立 acme 实例 `/root/.acme.sh-site`（token 取 `/root/.cf-token-site`），接入域仍用 `/root/.acme.sh`。acme.sh 的 `SAVED_CF_Token` 是每个实例一份，两 zone 挤在一个实例里会让其中一个续期静默失败——这是 `example.com` 与节点域名分属两个 Cloudflare zone 时的必做项。
* **挂载**：Caddy 站点只监听 `127.0.0.1:9443`，公网 443 仍归 sing-box；Reality 在跑时自动翻转。
* **伪装域名先借外部、装完再换自有**：安装向导只接受「已有站点的域名」或「外部能通 TLS 1.3 + h2 的域名」，不负责建站——安装路径上签证书、抢 443、等 Caddy 就绪任何一步失败都会留下半截节点。装完在菜单「伪装站点」给自己的域名建站，会先提示一次 SNI 变更（客户端须重拉订阅），确认后建站 → 翻到 `127.0.0.1:9443` → 自检 200 → 写 `VL_SNI` → 重载 sing-box；任一步失败都停在旧节点可用的状态。

验收：`curl -sk --resolve <域名>:9443:127.0.0.1 https://<域名>:9443/` 返回 200；`ss -ltnp | grep 9443` 只监听 127.0.0.1。

#### 安装流程关键输入项

| 配置项 | 默认值 | 行为说明 |
| :--- | :--- | :--- |
| 协议集合 | 两个都装 | `1` 两个都装 / `2` 只 Reality / `3` 只 Hy2；装完即固定，改集合要重跑安装 |
| Reality 监听端口 | `443` | 1-65535，被外部占用会提示更换；与 Nginx 共存时可改为其他端口 |
| Reality 伪装域名 | `www.icloud.com` | 需支持 TLS 1.3 的大厂 SNI 站点，禁止填本机 IP；自有域名装完后用菜单「伪装站点」建站替换（安装期不建站） |
| 域名 / 证书模式 | 自动检测旧域名 | 检测到旧域名可回车沿用；输入字母 `ip` 或本机公网 IP = IP 自签（仅 IP 直连，装完不可切换） |
| Cloudflare Token | — | 仅配置域名且无本地有效证书时需要；不给就中止安装（不再降级自签） |
| Hysteria2 主监听端口 | `8443` | UDP 端口，与 Reality 端口互斥 |
| Caddy 订阅端口 | `8444` | TCP 端口，独立托管订阅地址，不抢占 80 端口 |
| 节点名称前缀 | `Node` | 节点显示前缀，自动过滤特殊字符 |
</details>

<details>
<summary>🔗 多出口（链式落地）完整配置步骤（点击展开）</summary>

### 它解决什么问题

单机节点只有「入口即出口」一种形态。当你在两地各有一台机器时，常见需求是：

* 入口机线路好（延迟低、抗封锁），但落地 IP 不理想；
* 落地机 IP 干净（流媒体、注册、解锁），但本地直连它丢包严重。

出站中转让 **终端连入口机（加密伪装），入口机再把流量交给落地机出口**。原有直连节点保持不变，入口机可以同时挂多个落地；每条落地在入站里是一个独立用户，客户端用「同一个 443/8443 + 该用户自己的凭据」接入，由 `auth_user` 路由到对应落地。

### 拓扑

```
客户端 ──Reality/Hysteria2(443/8443, 基础用户)──────────► 入口机 ──► 直出（默认，不改动）
       ├─Reality/Hysteria2(443/8443, user exit1)─exit-out──► 落地 A ──► 目标站
       └─Reality/Hysteria2(443/8443, user exit2)─exit2-out─► 落地 B ──► 目标站
```

* 直连节点：`FN-TCP`、`FN-UDP`
* 出口 A：`FN-TCP-ISIF`、`FN-UDP-ISIF`
* 出口 B：`FN-TCP-SL`、`FN-UDP-SL`
* 后缀只是标签，可在菜单里改成 `JP`、`US`、`SG2` 等
* 面板里的出站行按出口逐行显示**解析后的落地 IP**（每次刷新实时解析，不缓存），连接本身仍用域名——落地机换 IP 时只要改 DNS 就自动跟随

### 约束（先看这一条）

**Hy2 出口要求落地机 UDP 可达；SS-2022 出口要求落地机 TCP 可达。** 入口机的出站协议按落地可达性选择：UDP 不通（安全组没放、被机房拦、或落地机只开了 TCP）就用 SS-2022；入口机的自检仍会报 `✗ 出站连不通`。

### 步骤一：准备落地机

在落地机上正常安装 Simple-Box，**启用 Hysteria2**：

1. 落地机的云厂商安全组 / 防火墙放行 `8443/udp`；
2. 记下落地机的订阅地址，形如：

   ```
   https://landing.example.com:8444/<24位token>/provider.yaml
   ```

   `provider.yaml` 里是该机全部节点参数。**不需要手抄密钥**，入口机会自己解析。

> 落地机自己不需要任何额外配置，也不用安装什么中转组件——它只是个普通节点。

### 步骤二：在入口机上新增出口

在入口机执行 `simbo` → `3. 出站管理` → `2. 新增出口`：

```
设置方式 [1=粘贴订阅地址导入 2=手动填写，默认 2]: 1
粘贴落地机的 provider.yaml 地址: https://landing.example.com:8444/<token>/provider.yaml
✓ 已导入落点 landing.example.com:8443
节点后缀 [EXIT2]: SL
✓ 出口 2 已保存（Hysteria2 → landing.example.com:8443，入口共用 443/8443）
✓ 出站连通性正常
```

* 粘贴地址后自动识别协议（Hysteria2 / SS-2022）、地址、端口、密码、SNI（找不到会直接报错）；手动填写时会先问出口协议；
* 方括号里是当前值，**回车即沿用**；保存后该槽会自动获得一套新的 uuid / 密码；
* 入口端口不再询问：所有出口共用 443/8443，端口冲突问题随之消失；
* 最后一行是自动连通性自检：`✓ 正常` / `✗ 连不通（端口没放行或密码不对）` / `⚠ IP 与落地机不一致（对方也在中转）`。

保存后脚本会立刻重建 `config.json`、刷新订阅并重启 sing-box，无需手工重启。

### 步骤三：验证四条链路

```
# 客户端里每条落地都有 Reality + Hy2 两条，出口 IP 应分别对应各自落地
FN-TCP-ISIF / FN-UDP-ISIF = 落地 A 的出口 IP
FN-TCP-SL   / FN-UDP-SL   = 落地 B 的出口 IP
```

1. `3. 出站管理` → `1. 查看出站详情`，核对每个出口的落点、标签，以及它对应的 `user exit<n>`；
2. `1. 原始订阅信息`，两个出口时应看到 **6 条**（2 直连 + 2×2 出口）；
3. 客户端重新拉订阅，逐个节点测出口 IP：`-ISIF` 两条应等于落地 A，`-SL` 两条应等于落地 B；
4. 直连节点测出来应等于**入口机**的 IP。

### 步骤四：编辑 / 删除出口

* `3. 编辑出口`：选编号后改落点、密码、后缀（不换协议；凭据保持不变）；
* `4. 删除出口`：选编号并确认，该槽的 inbound、outbound、route 规则与订阅节点一并移除，订阅与 `config.json` 回到删除前的单出口形态。

### 生成的配置长什么样

```json
"inbounds": [
  { "tag": "vless-reality-in", "listen_port": 443,
    "users": [ { "uuid": "<基础用户>" }, { "name": "exit1", "uuid": "<槽1>" },
                { "name": "exit2", "uuid": "<槽2>" } ] },
  { "tag": "hy2-in",           "listen_port": 8443,
    "users": [ { "password": "<基础>" }, { "name": "exit1", "password": "<槽1>" },
                { "name": "exit2", "password": "<槽2>" } ] }
],
"outbounds": [
  { "tag": "direct",    "type": "direct" },
  { "tag": "exit-out",  "type": "hysteria2", "server": "isif.example.com", "server_port": 8443 },
  { "tag": "exit2-out", "type": "hysteria2", "server": "sl.example.com",   "server_port": 8443 }
],
"route": {
  "rules": [
    { "auth_user": ["exit1"], "outbound": "exit-out"  },
    { "auth_user": ["exit2"], "outbound": "exit2-out" }
  ],
  "final": "direct"
}
```

`route.final = direct` 意味着**任何没有命中的流量都走直连**，中转只在 `auth_user` 命中时生效。所以出口既不加监听端口、也不影响直连节点；删掉一个出口只是少一个用户和一条规则。

### 排错

| 症状 | 原因 | 处理 |
| :--- | :--- | :--- |
| 出口节点连不上，日志 `recvmmsg: connection refused` | 落地机 UDP 端口没放行，或地址/密码不对 | `nc -zvu landing.example.com 8443` 验证；重新 import |
| 自检 `✗ 出站连不通` | 落地侧 UDP 不通 / 密码错误 | 见上一行；**UDP 不通的落地不能当出口** |
| 自检 `⚠ 出站 IP 与落地机不一致` | 落地机自己也在中转 | 在落地机删除它自己的出口，或换一台 |
| 新增的出口连不上，日志 `unknown UUID` | 客户端用的是旧凭据（槽被删过又重建） | 重新拉一次订阅；服务端 `config.json` 里该槽的 uuid 与订阅必须一致 |

### 延迟预期

中转必然叠加两段链路，延迟高于直连属正常：

* 上海 → 美西直连：约 100–160 ms
* 上海 → 美西（入口）→ 新加坡（落地）：约 300–350 ms

如果带标签的节点延迟和直连几乎一样，先确认客户端拉到的是新订阅（旧订阅可能还指着已删除的出口）。
</details>

<details>
<summary>❓ 常见问题解答 (FAQ)（点击展开）</summary>

#### Q1：没有域名可以使用吗？
完全可以。安装时在「域名」那一步输入字母 `ip`（直接回车会被拒绝，必须显式写 `ip`），或直接输入本机公网 IP，即生成 10 年期 IP 自签证书。客户端配置会自动注入 `skip-cert-verify: true`，网络连接质量、加密强度与正规域名证书完全一致。

#### Q2：为什么自签模式下订阅地址是 HTTP？安全吗？
这是为兼容主流客户端的必要设计：
1. 防导入阻断：主流客户端（Clash Verge、ClashX.Meta、Shadowrocket 等）拉取订阅时，底层 TLS 堆栈会严格阻断不受信任的自签证书导致无法导入；若用自签 HTTPS，用户必须手动将自签 CA 安装到系统受信任列表，极其繁琐。
2. 安全性保障：自签模式采用 HTTP 配合 24 位高强度随机 Token 路径隔离（例如 `http://<IP>:8444/<24位随机Token>/config.yaml`），全网扫描无法遍历订阅路径。建议在受信任网络下拉取；**要换成 HTTPS 只能重跑安装、在域名那一步填域名并签发证书**（证书模式装完即固定）。

> 订阅用 HTTP 还是 HTTPS 由 `CERT_MODE` 唯一派生：有真证书就是 HTTPS，自签就是 HTTP。没有可手改的字段——`SUB_PROTO` 早就删了，证书模式只能在安装期定。

#### Q3：机器上已有 Nginx 或其他 Web 站点，会有冲突吗？
互不影响，只需注意端口规划：
1. 80 端口零占用：Simple-Box 的 Caddy 专用于 8444 端口提供订阅地址，不监听 80 端口，80 端口完整留给既有 Web 服务。
2. 证书申请零冲突：域名证书仅走 Cloudflare DNS-01 API 验证，不走 HTTP-01，不需要占用 80 端口，与 Certbot 或 Web 服务器证书续签互不干扰。
3. 443 端口规划：
   - 若 443 端口已被 Nginx 占用，安装 Simple-Box 时将 Reality 端口设为其他端口（如 `20443`、`34443`）即可。
   - 若 Simple-Box 先占用了 443 端口，后续要把它让给别的服务，只能重跑安装向导、在协议集合里选「只装 Hysteria2」（或卸载）。

#### Q4：如果以后在同一台机器上用 Caddy 部署个人网站，卸载 Simple-Box 会受影响吗？
完全不会。Simple-Box 卸载时会自动扫描 `/etc/caddy/sites` 目录：
- 若检测到用户自建的其它站点配置，脚本会自动保留 Caddy 软件包、主 Caddyfile 及 `import sites/*.caddy` 引入行，仅安全移除本脚本的订阅配置并优雅重载，个人站点全程正常运行。
- 仅当 Caddy 是由本脚本全新安装且无任何外部站点时，才会彻底 purge 卸载软件包与配置。

#### Q5：域名证书申请失败，或者域名不在 Cloudflare 怎么办？
- 域名证书申请失败会**直接中止安装**（4.x 起不再降级自签）：降级的后果是「域名客户端全部 x509 失败，而日志说节点可用」。排查 CF Token 权限后重跑安装即可；确实要用 IP 直连，在域名那一步输入字母 `ip` 或本机公网 IP。
- 域名证书仅支持 Cloudflare DNS-01 API。若域名在其他注册商，推荐直接使用 IP 自签模式，或将域名 NS 免费托管至 Cloudflare。

#### Q6：能用 IPv6 连接节点吗？
不能。Simple-Box 是纯 IPv4 脚本：节点与订阅都绑定 `0.0.0.0`，**完全不含 IPv6 代码**，也不读写任何 IPv6 相关的 sysctl 或 ip6tables 规则——装了这个脚本不会动你的 IPv6 配置。若 VPS 仅有 IPv6 地址，请勿使用。

#### Q7：为什么仅支持 Ubuntu 24.04+ 和 Debian 12+？
这两个主流发行版的官方系统仓库已内置 Caddy（v2.6.2+），无需引入任何第三方软件源、第三方 GPG Keyring 或编译环境，即可实现极简、稳定、无外部网络依赖的自闭环安装与运行。

#### Q8：开启出站中转后，原来的直连节点会受影响吗？
不会。每个出口只是**主入站里多一个用户**（`exit1`…`exit5`）与一条 `auth_user` 路由规则，直连节点的 uuid/密码、443/8443 的监听与订阅条目完全不变。删除出口后用户、规则、出站与订阅节点一并消失，配置回到删除前的状态。

#### Q9：为什么中转节点比直连慢？
中转要多走一段「入口机 → 落地机」，延迟天然叠加。中转的价值是**落地 IP**，不是延迟。如果只是日常浏览，用直连；需要干净落地 IP 时再切到 `-SG` 节点。
</details>

<details>
<summary>🧪 安装后状态自检命令（点击展开）</summary>

```bash
systemctl status sing-box caddy --no-pager        # 检查服务运行状态
sing-box check -c /etc/sing-box/config.json       # 校验 sing-box 配置完整性
ss -tlnp | grep -E ':(443|8444)'                  # Reality / 订阅（出口不再单独监听）
ss -ulnp | grep -E ':8443'                        # Hysteria2（出口同样共用这个端口）
iptables -t nat -S PREROUTING | grep REDIRECT     # 4.0 起应为空（旧版端口跳跃规则会被安装时清理）
grep -oE '^EXIT[0-9]*_[A-Z_]+' /etc/sing-box/env.conf   # 只看出口字段名（不打印密码）
```

出站自检也可以在脚本里跑：`3. 出站管理` → `2. 新增出口`（或 `3. 编辑出口`）保存时会自动触发。
</details>

<details>
<summary>🌐 可选：让自有域名走直连（点击展开）</summary>

如果这台机器同时托管着你自己的服务（自建 DERP 中继、管理面板、订阅分发、SSH 等），这些流量应当直连而不是绕代理——DERP 尤其如此，走代理等于隧道套隧道，节点故障时 Tailscale 会一起失联。

在 `/etc/sing-box/env.conf` 里加一行，然后重新生成订阅即可：

```bash
DIRECT_SUFFIXES="example.com"          # 多个后缀用空格分隔
```

生成的 `config.yaml` 会在 `rules:` 段最前面插入对应的 `DOMAIN-SUFFIX,<后缀>,DIRECT`。留空（默认）则不插入任何规则。

模板与脚本本身不含任何私有域名，分享时无需删改。
</details>

<details>
<summary>🚪 可选：多入口节点（同一台落地，多个入口地址）（点击展开）</summary>

一台机器有多个入口（例如两台 realm 转发机加一台代理机都转回本机）时，用 `SUB_ENTRIES` 显式列出全部入口，订阅会给每个入口各出一条节点，而不是只发一条 base 节点：

```bash
SUB_ENTRIES="CN2-US=rscn2.example.net 4837-US=rs4837.example.net FlawlessNode-US=fn.example.net:38145"
```

- 条目格式 `LABEL=host[:port]`，空格分隔；不写端口就用该协议的监听端口（Reality 443 / Hy2 8443）。
- 节点名为 `<NODE_PREFIX>-<TCP|UDP>-<LABEL>`（上例即 `GOLD-TCP-CN2-US`）；`config.yaml` 会把每个入口地址都加进 `DIRECT` 规则。
- host 只支持域名或 IPv4；label 只能用 `[A-Za-z0-9._-]`，不可重复。
- 槽位（链式出口）节点不受影响，仍连 `CONNECT_HOST`。
- 留空（默认）= 原来的单入口行为，产物逐字节不变。
- 改完执行 `simbo regen`（或菜单 5 → 仅重渲染），客户端重拉订阅。
</details>

<details>
<summary>🔧 可选 env 键速查（LINK_FP / HY_LISTEN / EXIT&lt;n&gt;_TCP_ONLY）（点击展开）</summary>

```bash
LINK_FP="Chrome155"          # links.txt 的 Reality 指纹覆盖（写 fingerprint=），空 = 默认 fp=chrome
HY_LISTEN="::"               # Hy2 入站监听地址，空/0.0.0.0 = IPv4；:: = IPv6 双栈
EXIT2_TCP_ONLY="true"        # 该槽在订阅里只出 Reality(TCP) 节点，不暴露 Hy2(UDP) 节点
```

- 三个都是可选键，改完 `simbo regen`；`EXIT<n>_TCP_ONLY` 对 SS-2022 槽自动等价（SS-2022 槽由协议本身决定只出 TCP 节点）。
- `LINK_FP` 只影响 `links.txt`；`provider.yaml` / `config.yaml` 仍写 `client-fingerprint: chrome`。
- `HY_LISTEN="::"` 需要落地机有公网 IPv6；入口机 `EXIT<n>_SERVER` 写 IPv6 字面量、`SNI` 写域名。
</details>

---

### 📄 开源许可证

本项目采用 [MIT 许可证](LICENSE)。

## 开发与回归

```bash
bash -n simple-box.sh            # 语法
bash test-regression.sh          # 全量回归（普通用户即可）
```

套件全部在 `mktemp` 沙箱里跑、系统命令有桩，不需要 root；`simple-box.sh` 的 EUID 检查只在真正执行时生效。`.github/workflows/ci.yml` 在每次 push / PR 跑同样的两件事（静态检查 + 全量回归）。
