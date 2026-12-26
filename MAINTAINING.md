# 维护约定

这份文档记录改这个脚本时反复踩到的坑，以及验证方式上的硬性要求。不是功能说明，改代码前读一遍能省一次返工。

## 一、改权限前，先确认谁要读这个文件

`cert/private.key` 曾被设成 `600 root:root`，理由是「私钥不能给别的用户读」。结果 caddy 直接起不来：

```
loading tls app module: provision tls: loading certificates:
open /etc/sing-box/cert/private.key: permission denied
```

caddy 以 `caddy` 用户运行，要用私钥做 TLS。正确值是 `640 root:caddy`：其它本地用户进不来，caddy 能读。

改任何文件权限前，先跑一遍确认读者是谁：

```bash
systemctl show caddy -p User -p Group
systemctl show sing-box -p User -p Group
sudo -u <服务用户> cat <文件> >/dev/null && echo 可读 || echo 不可读
```

`env.conf` 是 `600 root:root` 没问题——只有以 root 运行的脚本和 sing-box 读它。

## 二、加参数放行某个检查前，先问这个检查为什么存在

一个检查项被「误报」时，先确认它想防什么，再决定是放宽还是修调用方。历史上 `check_range_conflict` 就这样被加过一个 `skip` 参数，调用方把要校验的端口本身传进去跳过比较，恰好关掉了这个函数唯一存在的意义。

不要为了消掉一条提示而加旁路参数；如果整个检查确实不再需要（例如 4.0 移除了端口跳跃，连带删掉 `check_range_conflict`），就把它和它的调用点一起删干净，而不是留一个永远为真的判据。

## 三、回滚必须验证「回滚后真的恢复了」

历史教训：旧 `render_and_reload` 里的回滚在 `write_singbox_config` 已经覆盖正式配置之后才 `cp` 备份，备份到的是刚写的坏配置，回滚等于把坏配置复制回自己，从未生效。

现在的回滚是事务式的（`_txn_begin` / `_txn_commit` / `_txn_rollback`，见 §二十二）：**写盘前**把 `env.conf` 与 `config.json` 备份到同目录 0600 临时文件；**提交点 = sing-box 重启/启动成功**（纯订阅菜单是订阅渲染 + Caddy 监听校验成功）。提交点之前任何一步失败 → 同时恢复两个文件并重读 env；若事务开始前服务原本 active 且已经尝试过重启，再用旧配置补一次 `systemctl restart`。提交点之后失败不回滚（避免「env 旧、运行态新」）。回归 57.1–57.3 用桩制造 check 失败 / restart 首次失败 / 提交点后失败，字节级断言恢复结果。

`update_singbox_core` 的内核回滚是有效的（先备份旧二进制再装新的），保留。

内核升级现在还会按 GitHub API 返回的 asset `digest` 校验安装包：校验发生在解压与替换之前，不符就中止且现网二进制不动。备份二进制显式 `chmod 755`——`cp` 覆盖已存在的同名文件时不改权限，回滚会得到不可执行的内核。

**`load_env` 有一处已知差异，不要当成 bug 修掉。** 它把 `source` 的返回码吞掉（`if . "$ENV_FILE"; then :; fi`），所以 env.conf 语法坏掉时不再中止，而是带着已加载的部分继续。原本 9 处 `set +e` 包裹的调用点语义不变；只有裸调它的 `menu_camo` / `menu_exit` 从「中止」变成「继续」。这个函数在回归套件里没有执行型断言，改它必须在一次性机器上手工验。

**env.conf 的写入必须原子且逐字段转义。** 先写同目录 0600 临时文件再 `mv -f`（中途中断不会留下半截配置）；每个值都过 `_env_dq`（换行压平，反斜杠、双引号、`$`、反引号转义）。`load_env` 是用 `.` 执行这个文件，任何未转义的 `$(...)` 都是 root 执行入口——订阅导入的字段以前正是这样进来的。对应的回归在第 44 组。

## 四、测试不能顺着实现写

写 `check_range_conflict` 的测试时，D4 用例断言「传 skip 时跳过主端口」——这正是错误实现的行为。测试全绿，缺陷还在。

断言要来自需求，不来自代码：

```
错误：skip 参数应跳过主端口
正确：范围包含主端口必须拒绝
```

如果一个测试是照着刚写的实现反推出来的，它只能证明代码和测试一致，不能证明代码正确。

## 五、改菜单编号要同步所有依赖编号的测试

菜单从 9 项减到 8 项时，卸载从 `8` 变成 `7`。主套件同步了，另一个专项脚本里 4 处 `printf "8\ny\n"` 漏了，导致卸载从未执行，13 项断言全部落空。

改编号后全局搜一遍：

```bash
grep -rn 'printf "[0-9]\\n' ~/.hermes/cache/scratch/*.sh
```

## 六、sed 的 a 命令会吃掉行首空格

用 `sed -i "/^rules:/a ${rule}"` 插入 YAML 规则时，`rule` 开头的两个空格被吃掉，生成非法缩进：

```yaml
rules:
- IP-CIDR,10.0.0.1/32,DIRECT    # 顶格，非法
```

改用 awk 原样写入：

```bash
awk -v rule="$rule" '{print} /^rules:[[:space:]]*$/ && !done {print rule; done=1}' f > f.tmp && mv f.tmp f
```

## 七、apt purge 遇到改过的 conffile 必须非交互

`/etc/caddy/Caddyfile` 被脚本改过，`apt-get purge` 时 dpkg 会弹 conffile 询问。脚本里 stdin 是管道，无人应答直接 EOF：

```
end of file on stdin at conffile prompt
```

包卡在 `iU` 半安装状态，之后任何 apt 操作都失败。必须：

```bash
DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq \
    -o Dpkg::Options::="--force-confold" caddy
```

## 八、写系统配置要能区分归属

BBR 曾无条件覆盖 `/etc/sysctl.d/99-bbr.conf`，卸载时只要文件存在就删。在本来就开着 BBR、或有自己配置的机器上，安装会覆盖、卸载会把系统切回 cubic——比装之前更糟。

现在写入时打标记，卸载只删带标记的：

```bash
BBR_MARK="# managed-by: simple-box"
grep -q "^${BBR_MARK}" "$BBR_CONF" || return 0   # 不是自己的，不动
```

任何写 `/etc` 下共享位置的操作都该这样。

### 例外：靠文件名覆盖，而不是改对方的文件

网络基线用的是另一种接管方式：不修改、不删除服务商的 `99-bbr.conf` / `99-network-tuning.conf`，而是写自己的 `99-zz-simbo-net.conf`。`sysctl.d` 按文件名字典序应用，`99-zz-*` 排在它们之后，所以同名键以本脚本为准。

判据（三条同时满足才允许这么做）：

1. 只写自己的文件，对方文件的字节一个都不动（回归里用 sha256 断言）
2. 卸载能完整移除自己的文件——包括旧版文件名。改名时必须迁移旧文件，否则「卸载后旧配置在下次启动又生效」
3. 明确知道自己在覆盖谁：安装日志里必须打印被覆盖的文件名

反例：`/etc/sysctl.conf` 在 `sysctl.d/*` 之后应用，优先级比任何 `99-zz` 都高。安装时会检测并告警，但脚本不做自动修改。

## 九、校验函数返回失败，调用方必须接住

`write_env_config` 加了空值校验后返回 1，但调用方没检查：

```
内部错误: 环境变量缺失 (vl_privkey)，已中止写入
✓ 节点名称前缀已更新为: PERMTEST
```

第一行拒绝写入，第二行照常报成功。加了校验却没接住，比不加更危险——它制造了「有保护」的错觉。

现在 5 个调用点全部 `if ! write_env_config; then ... continue; fi`。

## 十、测试脚本自身也会骗人

今天遇到的测试 bug：

- `set -u` 下被测函数引用的颜色变量未定义，脚本静默退出，看起来像功能失败
- `$(func 2>&1)` 抓不到 `echo -e` 写到 stderr 的内容
- awk 提取函数体时被内部 heredoc 提前截断
- 用 `chmod` 在断言前替被测代码「修好」状态，等于自欺

测试失败先怀疑测试，再怀疑代码。

## 十一、坏 IPv6 会让每个连接白等 200-300ms

某节点上所有双栈域名的 TCP 握手都要 203ms，`ping` 到同一个 IP 却只有 1.7ms。原因是机器有全局 IPv6 地址、有默认路由，但实际连不出去：curl 和 sing-box 用的 Go dialer 都会先试 IPv6，等 200-300ms 无响应才回退 IPv4。强制 IPv4 后立刻降到 2ms。

这不是域名问题，是主机配置问题。它表现为「所有目标一起慢」，很容易被误判成「这个 SNI 的 CDN 节点远」——排查顺序应该是先看 `curl -4` 和默认的差值。

4.x 起脚本不再探测也不再改 IPv6（纯 IPv4 架构，不读 `/etc/sysctl.d/99-disable-ipv6.conf` 也不写）。遇到上面这种「双栈域名比 `curl -4` 慢 200ms 以上」的现象，按主机问题处理：确认 `ping6` / `curl -6` 是否真的不通，需要就由运维在系统层关掉 IPv6，脚本不代劳。

**唯一的例外是「出站地址族策略」（见第十八节）**：那是用户在菜单里显式选择的一条 sing-box 配置，不改宿主机、不在渲染路径做任何探测；只在菜单切换 `prefer_ipv6` 时用 `curl -6` 做一次软告警，不拦截。回归 20.1 因此只查宿主机层面的痕迹（`/proc/sys/net/ipv6`、`net.ipv6.`、`disable-ipv6`），不禁止出现 `prefer_ipv6` 这类取值。

## 十二、升级路径不能在活节点上测，raw 有 CDN 缓存

`reinstall_with_latest` 用 `cmp -s` 判断「仓库版本是否等于本地」，但 raw.githubusercontent.com 有 CDN 缓存，push 之后几分钟内仍会返回旧内容。结果是「本地已是最新」被误判成「有新版本」，把旧脚本装回去再跑一遍安装向导。

更糟的是它原本无条件进安装向导：在跑着真实节点的机器上测一次，UUID、密钥、short-id、订阅 token 全部换新，客户端集体失效。这个错误当天在同一个节点上发生了两次。

现在的规则：

- 获取失败 → 中止，不回退到重装
- 已是最新 → 二次确认，默认不动手
- 有新版本 → 只替换脚本文件，重装需显式回答 y

测试这类路径请在没有 sing-box 的机器上做（`/usr/local/share/simple-box` 不存在时走的就是「有新版本」分支），或者先备份 `env.conf`。

**脚本升级拆成三个子项，不要再用「拉最新 → 直接重装」的单一路径。** 菜单 5 现在是：

- **更新脚本**：先取 `main` 的最新 commit SHA（GitHub API），再拉 `<sha>/simple-box.sh` 不可变路径。直接拉 `raw/main` 不行：CDN 忽略客户端 `Cache-Control`，query string 也不保证穿透旧缓存，刚 push 完可能拿到旧内容把脚本静默降级。API 失败/限流才回退 `raw/main` 并提示。
- **仅重渲染**：`render_and_reload`（单次渲染链路，见 §二十二），不联网、不走安装向导。
- **完整重装**：安装向导，凭据默认沿用。

两条实现约束，改动时别丢：

1. **换脚本后的重渲染必须起新进程**（`bash "$target" regen`）：当前进程内存里是旧脚本的 `render_py`，原地调用等于没换。子项 2/3 也统一走 `_simbo_run_disk`，菜单进程是旧版时同样安全。
2. **产物比对只报 md5 与备份路径，不打印内容或 diff**：`config.json` 与订阅三件套里有私钥、Hy2 密码、订阅 token；日志会进 journal 与终端回滚。备份目录 `/etc/sing-box/backup/regen-*` 700、文件 600，只留最近 5 份。

验收标准仍是**四份产物逐字节不变**（`config.json` + 订阅三件套的 md5），不是「服务 active」：重渲染把订阅 `server` 改回默认 IP、或把站点/翻转状态改掉时，服务、端口、订阅端点全都正常，只有客户端连错。升级后还要回读机器的安装期定制项——连接地址（`CONNECT_HOST`）、端口、协议集合、站点文件是否仍在 `sites/`——这些不落库，只由 env 与 `sites/` 现场推导，改回默认值时没有任何告警。

## 十三、一个 acme 实例只能存一个 zone 的 token

`acme.sh` 把 Cloudflare 凭证存成 `SAVED_CF_Token`，而它是 **每个 home 一份**，不是每个域名一份：`_saveaccountconf_mutable` 写的是 `$ACCOUNT_CONF_PATH`。

所以同一个 `~/.acme.sh` 里同时挂「接入域（ducto.net）」和「内容域（yuzhaizu.com）」时，**后签的那个会覆盖前者**。表面一切正常（`acme.sh --list` 两个域名都在、续期时间都排好了），到点续期才会失败，而 cron 输出进 `/dev/null`——直接静默。

规则：一个 zone 一个 home。接入域用默认 `~/.acme.sh`，内容域（伪装站）用 `~/.acme.sh-site`，各自有独立 `account.conf` 与 cron 行；token 分别放 `/root/.cf-token`（接入）与 `/root/.cf-token-site`（内容）。`issue_site_cert` 已经这么做了，`acme_site_home_ensure` 负责按需创建 home 并幂等挂 cron。

验证不能只看 `--list`：要拿**每个 home 的 token** 去它声称的 zone 里各写一条 TXT 再删掉。能写才叫「这个 zone 的续期可用」。

## 十四、证书模式是安装期的常量，不是运行期的状态

`CERT_MODE` 只由 `issue_cert_bundle` 赋值，运行期没有任何代码路径改它；订阅里的 `skip-cert-verify` 与链接里的 `insecure=` 都由它派生，因此 `HY_SKIP_CERT` 这个字段被删掉了（4.x）。

代价与约束写在这里，免得以后有人「顺手加个开关」：

- 安装时填域名 = LE 证书；输入字母 `ip` 或本机公网 IP = IP 自签。两种模式之后都不能中途切换，要换只能重跑安装向导（凭据会轮换，客户端要重新拿订阅）。
- 域名证书申请失败**直接中止安装**，不再降级自签。降级的后果是「域名客户端全部 x509 失败，而日志说节点可用」。
- `proto_enable_hy2` 找不到该域名的证书时一律中止，不再为「旧 skip 节点」开例外——那个例外正是两份状态并存的根源。
- 套件 38.1–38.11 守这条：env 不写 `HY_SKIP_CERT`、生成器从 `CERT_MODE` 派生、domain/selfsigned 两种输出各一条、运行期不得赋值 `CERT_MODE`，以及「实际 IPv4 只有等于本机公网 IP 才进入自签」。改断言之前先想清楚是不是在放宽不变式。

## 十五、重装默认沿用凭据

重装向导会读入 env 里现有的 `VL_UUID / VL_PRIVKEY / VL_PUBKEY / VL_SHORTID / HY_PASS / SUB_TOKEN`，默认原样沿用；只有显式回答 `y` 才会轮换。菜单里那句「重装会让客户端失效」的旧文案一并删了。

规则：

- 轮换是**显式选择**（`rotate_creds` 初值 `N`），默认不轮换。写代码时不要把 `ask` 的默认值设成 `y`。
- 沿用 token 时，`web/<token>/` 目录必须保留：清理规则是 `find "$WEB_DIR" -mindepth 1 ! -name "$sub_token" -exec rm -rf`，改这条之前先想清楚「沿用」路径。
- 套件 39.1–39.5 守这条（读入、三处沿用、显式轮换、目录清理、菜单文案）。变异自检：把默认改成 `y`、把 `keep_hypass` 丢掉、把 `-name` 条件删掉，三处都应变红。

这是「配置靠重装实现」这个方向的前置：重装不再有凭据代价，后面把协议集合、443 归属挪到安装期才划算。

## 十六、443 上已有站点时，安装阶段就交接

「先有网站、后装节点」是真实用法（AGI Signal / HW Signal 这类）。安装 `[1/3]` 现在会看选中端口的持有者：

- 持有者是 **caddy** 且 `/etc/caddy/sites` 里有站点块 → 列出域名（多个时让用户选）→ `site_handover_to_loopback` 把它改成 `https://<域名>:9443 { bind 127.0.0.1 }` → `caddy validate` + reload + 回环 HTTPS 探活 → 腾出端口
- 交接成功后 **`VL_SNI` 强制等于该域名**，不再允许填写别的 SNI：回落目标是刚搬走的那个站点，SNI 对不上就会打到 404
- 持有者是别的进程（nginx / docker 里的 nginx / python…）→ 明确报「本脚本只接管 Caddy 站点」，不静默降级
- 交接失败（校验/重载/探活任一步）→ 自动把站点翻回原样，然后重新问端口

只支持 Caddy 是**有意为之**：舰队 7 台都没有 nginx，443 全是 sing-box；为不存在的场景维护第二套配置改写不划算。

**每个输入循环都要有 `ASK_EOF` 守卫**，不是只给端口循环加：域名、SNI、Hy2 端口、订阅端口四个循环原来都没有，管道喂答案耗尽时会空转（实测刷了一万行「必须填域名」）。套件 35.6 按「`while true` 个数 ≤ `ASK_EOF` 出现次数」机械检查。

**443 被 Caddy 站点占着时，`[1/3]` 会就地交接，并且不再问 SNI**（SNI 固定为被搬走的那个站点）。照搬固定行数喂答案的脚本会整体前移一位：域名答案被当成「是否沿用」、端口答案被当成域名，一路错到底而每一步都显示「✓」。喂答案前先判断这台机器的 443 归谁，或者装完立刻回读 env（见下）。套件 40.1–40.7 守交接本身的行为。

## 十七、协议集合是安装期的常量

`PROTO_SET`（env.conf）= 这台机器装了哪些协议，取值只能是 `PROTOCOLS` 的非空子集。安装向导第一问决定它、重装默认沿用，**运行期没有任何路径改它**。

- 已删除：`proto_enable_reality` / `proto_enable_hy2` / `disable_protocol` / `menu_protocol` / `current_set` / `regen_from_scope`，主菜单不再有「入站管理」（3–8 前移为 2–7）。要增删协议就重跑安装，凭证默认沿用、客户端订阅不用改。
- 渲染：`render_config_from_env` / `render_subs_from_env` 都无参、只读 `env.conf`；`render_py --config` 只在 `render_config_from_env` 里调用（35.1）。订阅渲染以 `config.json` 的 inbound 为准（`--active-inbounds`，§二十二）——配置是集合的产物，渲染失败会表现为「订阅少一条」，而不是「订阅指向没人监听的端口」。
- 安装期检查只有两处，都不写配置：`reality_target_check`（站点证书可用 / 有站点时 Reality 必须占 443 / 无站点时探测外部 SNI 的 TLS 1.3 + h2）、`hy2_cert_sync`（域名模式缺证书即中止，不回退自签）。
- **翻转状态不落库。** 没有 `SITE_FILE` / `FLIP_HOST` 字段，`FLIP_PORT` 是常量 `9443`；唯一入口是 `flip_site <on|off> <域名>`——现场用 `site_file_for` 解析站点，改完 `caddy validate`，失败还原文件并 reload。没有站点（外部 SNI）时它什么都不做、返回 0。
- **换伪装域名、或把 Reality 从集合里去掉时，旧站点必须搬回公网 443。** 翻转是站点块上的状态，不跟 env 走：`install_node` 在写 env 之前按**旧的 `VL_SNI`** 现场解析站点，不一致就 `flip_site off <旧域名>`，否则站点永久留在回环上，公网 443 空着（探测者拿到 connection refused，比不伪装更可疑）。
- 面板：不在集合里的协议显示 `[未安装]`；在集合内但配置缺 inbound 显示 `[配置缺失]`（= 渲染失败，重装）。
- 套件 15.13–15.15（三种集合）、16.x（安装期检查）、27.x（`PROTO_SET` 只由 `ask_proto_set` 与 `write_env_config` 赋值）、35.6 守这些。变异自检：让渲染无视 `PROTO_SET`、删掉 env 落库行、让 `hy2_cert_sync` 缺证书放行，三处都应变红。
- 存量节点（env 里没有 `PROTO_SET`）默认按「两个都装」跑，换脚本不需要改 env；这个字段会在下一次写 env（改订阅参数 / 重装）时补上。

## 十八、出站地址族策略是运行期的显式选择

`OUTBOUND_STRATEGY`（env.conf，可选）= 落地机连目标网站时优先哪个地址族。取值只能是 `""`（默认，不干预）/ `prefer_ipv4` / `prefer_ipv6` / `ipv4_only`，**空值不产生任何字段**，渲染结果与历史实现逐字节等价（回归 51.1 + 49.1 守这条）。

- **只作用 `direct` 出站**：`build_config` 给 `direct` 加 `domain_resolver`，`exit<n>-out` 一个字段都不加，链式拨号行为不变（51.2 守）。
- **加了 `dns.servers` 就同时写 `route.default_domain_resolver`（保守做法）**：1.14 起 outbound 用域名地址依赖解析器，entry 机的出口落点全是域名（`*.ducto.net`）。实测只加 `dns.servers`、不写默认解析器也能过 check——「只配一个 DNS server 时内核自动拿它当默认」；但那条捷径在多 server 时失效。反方向更硬：只写 `default_domain_resolver` 而没有同名 server tag 是 `FATAL: default domain resolver not found`。所以两者同时写：`dns` 提供解析器，`route.default_domain_resolver` 显式绑定。
- **取值白名单写两层**：`write_env_config` 写库前拒绝（51.6），`build_config` 渲染前拒绝（51.4）。非法值在 sing-box 1.14 不是警告，是 `FATAL: unknown domain strategy`，等于节点起不来。
- **重写 env.conf 必须保留**：走 `DIRECT_SUFFIXES` 同一条「从旧文件捞回」路径（51.5 守）。新键不加进 `OPTIONAL_ENV_KEYS` 的话，菜单改一次别的参数就丢。这些键都用 `${VAR+x}` 判定「未定义」而不是 `-z`：unset 才捞回旧值，显式空串（菜单选「默认」/ 输入 `-`）必须覆盖清空（51.8 / 52.1 守）。
- **菜单入口在「2. 出站管理」→ 5**，不动主菜单与既有子项编号（§5）；保存走 `apply_exit_reload`（`write_env_config` → `render_and_reload` 单次渲染，事务包裹，§二十二）。
- **探活只在菜单里做一次**（`curl -6 … api6.ipify.org`），渲染路径保持确定性、无网络依赖（§四、§十）。探活失败只是黄字提示 + `confirm_yes` 二次确认，不拦。
- 存量节点：env 里没有该键 = 默认行为，换脚本不需要改 env；第一次在菜单里保存时补上。

## 十九、多入口节点（SUB_ENTRIES）是显式的 env 字段

同一台落地有多个入口（realm 转发机 + 代理机都转回本机）时，用 `SUB_ENTRIES`（env.conf，可选）显式列出全部入口：空格分隔的 `LABEL=host[:port]`。**空值 = 单入口（`CONNECT_HOST` + 协议端口），产物与历史逐字节一致**（回归 55.1 + 49.1 守这条）。

- **语义是「替换 base 节点」**：非空时不再输出那条 `<NODE_PREFIX>-<PROTO_LABEL>`，而是每个条目 × 每个协议出一条 `<NODE_PREFIX>-<PROTO_LABEL>-<LABEL>`；条目给了端口就用它（realm 转发的高位端口），否则用该协议端口。**槽位（链式出口）节点不受影响**，仍连 `CONNECT_HOST`，所以 `config.yaml` 的 DIRECT 规则始终保留 `CONNECT_HOST`，再追加每个入口 host。
- **校验写两层**：`validate_sub_entries`（bash，`write_env_config` 写库前拒绝）与 `parse_entries`（渲染器，`SystemExit`）。口径一致：host 只接受域名或 IPv4（IPv6 未支持，别半支持）；label `[A-Za-z0-9][A-Za-z0-9._-]*` 且不可重复；端口 1–65535。非法值在渲染器里会抛异常而不是产出半截订阅。
- **重写 env.conf 必须保留**：与 `DIRECT_SUFFIXES` / `OUTBOUND_STRATEGY` / `LINK_FP` 同一条「从旧文件捞回」路径，`+x` 判未定义（55.7 守）。
- **不要再用「手工往 token 目录补节点」的做法**：那套在 `regen` 后必丢（rsisp 的 4837 / FlawlessNode 两条曾靠手补维护）。有多个入口就写 `SUB_ENTRIES`，重渲染一次三件套全由 env 派生。

## 二十、基础加固约定（ask 输出变量 / 出口探活）

- **`ask` / `ask_trim` / `confirm_yes` 的内部读入变量固定叫 `__simbo_in`**，不要改回 `_in`：bash 动态作用域下 `local _in` 会遮住调用方的同名变量，`printf -v "_in"` 写进的是函数自己的 local，调用方永远拿到空值。输出变量名由调用方决定，函数内部不得复用任何常见短名。
- **`exit_health_check` 的探活端口动态申请（`bind(("127.0.0.1", 0))`），不再写死 11080**；临时 sing-box 在子 shell 内启动，`trap ... EXIT` 负责 kill + 删临时配置。**trap 里不能写 `exit 0`**：`report_exit_health` 依赖 0/1/2 三态（命中 / 连不通 / 出口 IP 不一致），子 shell 退出码就是函数返回值。不再写 `/tmp/exitprobe.result`（从未有读取方），不一致原因直接打到 stderr。
- 死函数（`proto_label`、Bash 版 `node_port`、`hydrate_exit_vars`）已删；测试里需要回填槽位内存态时用测试文件内的 `hydrate46` 辅助函数，不要在生产脚本里复活它们。

## 二十一、大写单轨状态模型（env.conf 字段名即变量名）

- **全脚本只有一套状态：`env.conf` 的大写字段**（`NODE_PREFIX`、`CONNECT_HOST`、`VL_SNI`、`EXIT<n>_*` …）。`set_env_scene` / `sync_env_locals` 已删除，不要再引入任何小写镜像变量；`install_node` 的输入草稿统一用 `d_*` 前缀，落盘前一次性赋给大写变量。
- **`load_env` 末尾调用 `apply_env_defaults()`**：只补读侧真正依赖的两个键——`CONNECT_HOST="${CONNECT_HOST:-${SERVER_IP:-}}"`、`TARGET_HOST="${TARGET_HOST:-$CONNECT_HOST}"`。**不要在这里补 `HY_PORT`/`SUB_PORT`/`CERT_MODE`，也不要归一化 `SERVER_IP`**：老 env 缺这些键时旧语义是「空 = 未配置」，读侧补默认值会让老机器凭空多出 hy2 入站或改掉 `SERVER_IP` 语义。写侧默认值只在 `write_env_config` 的 local 里做。
- **`write_env_config` 三条硬规则**：
  1. 归一化/默认值先算在 `local`（`_connect_host`、`_target_host`、`_hy_port` …），校验或 `mv` 失败时**绝不改全局大写变量**；`mv -f` 成功后才回写。
  2. 可选键（`OPTIONAL_ENV_KEYS`）与槽位字段（`EXIT_SLOT_FIELDS`）统一走 `${!k+x}`：内存已定义（含显式 `""` 清空）写内存值；unset 且旧 env 存在则从旧文件捞回，并经 `_env_recover` 按 `_env_dq` 的逆规则反转义（`printf '%b'`）后再统一 `_env_dq` 写出，避免 `$`/`"`/`\` 被二次转义。各可选键白名单校验保持独立（`OUTBOUND_STRATEGY`/`LINK_FP`/`HY_LISTEN`/`SUB_ENTRIES`）。
  3. `EXIT<n>_*` 未 `load_env` 时也不得写空：unset 的槽位字段从旧 env 捞回；删槽路径靠 `exit_slot_set ... ""` 显式定义来清空。

## 二十二、单次渲染链路与事务边界（胶水层已删除）

**`env.conf` 是渲染的唯一输入源**。`overlay_env` / `state_overlay_args` / `prepare_env` / `render_env` / `write_singbox_config` / `generate_full_client_config` / `apply_exit_config` / `persist_exit_vars` / `render_set` / `regen_subscription` 已全部删除；不要再以「内存态先渲染、后落盘」为理由加回临时 env 副本。

**唯一链路（`_render_and_reload`）**：

1. `ensure_all_slot_creds`：遍历 `exit_active_slots` 调 `exit_slot_creds`（生成即 `env_put_kv` 落盘，fail-closed：`$ENV_FILE` 不存在直接报错）
2. `render_config_from_env`：`render_py --env $ENV_FILE --config $CONF_FILE`，**全流程只写一次 `config.json`**；443 翻转目标现场用 `site_file_for` 派生，总是显式传 `--handshake-host/--handshake-port`（CLI 无条件覆盖 env，杜绝残留 `VL_HANDSHAKE_*` 生效）
3. `sing-box check` → 启动/重启 `sing-box`（**事务提交点**）
4. `render_subs_from_env`：`ensure_template || true` → `ensure_all_slot_creds` → `render_py --env $ENV_FILE --web $WEB_DIR ... --active-inbounds "$(current_inbounds)"`
5. `setup_caddy_subscription` + `verify_caddy_listening`

**渲染器契约**：

- `--active-inbounds` 区分 `None` 与 `""`：传了（含空串）就按 `config.json` 实际存在的 inbound tag 过滤 `provs` 与 `slot_protos`；`""`（`$CONF_FILE` 缺失或解析失败）→ 0 个节点（含槽位），策略组只剩 `DIRECT`；不传（None）按 `PROTO_SET` 渲染。回归 57.4 守这条。
- `--web` 分支先做非空校验（`SUB_TOKEN`、`VL_UUID`、`VL_PUBKEY`、`VL_SHORTID`、`HY_PASS`、`CONNECT_HOST/SERVER_IP`），任一缺失 `SystemExit` 拒绝写盘（空 token 不再写到 web 根目录）。`--config` 单独渲染不受这条约束。
- Hy2 订阅的有效 SNI 统一为 `TARGET_HOST or srv`（不读 `HY_DOMAIN`），同时用于 `sni:` / `?sni=` 与 `insecure=` 的 `is_ip()` 判定。
- `Env` 解析同时接受 `KEY="value"` 与 `KEY=value`（老 env / 手改 env 可能是裸值；旧 overlay 会重新加引号，直读 env 必须等价识别，现网 sdde/sdhk 就是裸 `NODE_PREFIX=`）。
- `_write` 用同目录临时文件 + `os.replace`，三件套不存在半写窗口。

**事务（`_txn_begin` / `_txn_commit` / `_txn_rollback`）**：

- 覆盖入口：`apply_exit_reload`、`build_camo_site` 切 SNI、`menu_sub_module` 三个分支。`_txn_begin` 在 `write_env_config` 与 `ensure_all_slot_creds` **之前**备份 `env.conf` 与 `config.json`（同目录 0600、登记 `TMP_CLEANUP`），并记录服务当时是否 active。
- 提交点：`_render_and_reload` 在 sing-box 重启/启动成功后置 `_TXN_COMMITTED=1`；纯订阅菜单在 `render_subs_from_env` + `setup_caddy_subscription` + `verify_caddy_listening` 全部成功后由调用方 `_txn_commit`。
- 提交点之前失败：`_txn_rollback` 原子恢复 `env.conf` + `config.json`、`ENV_LOADED=""` 后重读 env；**只有事务开始前 sing-box 为 active 且已尝试过重启**时才补一次旧配置 `systemctl restart`（原本 inactive 不重启）。
- 提交点之后失败：不回滚（`_txn_rollback` 见 `_TXN_COMMITTED=1` 只清理备份），报错提示排查后跑 `simbo regen`。
- `_txn_commit` 显式 `rm -f` 备份文件并清空 `_TXN_*`；备份不残留。
- 回归 57.1–57.4：用沙箱内核桩制造 check 失败 / restart 首次失败 / 提交点后 `render_subs_from_env` 失败，字节级断言 env/config 的恢复或保持。

**测试夹具说明**：`test-regression.sh` 顶部有一组测试专用 shim（`render_env` / `render_set` / `apply_exit_config` / `generate_full_client_config` / `regen_subscription` / `write_singbox_config`），只负责把「内存/覆盖 → 临时 env → 调真实 `render_py`」；生产脚本里不得复活这些函数（26.1 守）。新行为断言（35/49/54/55/57）直接调生产函数或 `render_py`。

## 验证清单

改完跑仓库里的套件，这是唯一一套（旧的 `/tmp/r22.sh`、`r23b.sh`、`final_verify.sh` 已废弃并删除）：

```bash
cd ~/Simple-Box && sudo TARGET_SCRIPT=$PWD/simple-box.sh bash test-regression.sh
```

带 `caddy` / `mihomo` 的机器会多跑 15.20/15.21 与 31.10（缺二进制则跳过），计数以当次输出为准。全部通过才算完成。

第 35 组把几条「机械不变式」变成了红灯，不再靠记性：`render_py --config` 只能在 `render_config_from_env` 里、`render_py --web` 只能在 `render_subs_from_env` 里、`render_config_from_env` 只能由 `_render_and_reload` 调用、清 `ENV_LOADED` 只能发生在 `write_env_config`（写后必清）、`mktemp` 要登记 `TMP_CLEANUP`、每个 `menu*` 循环都要能在 stdin 关闭时退出。新增路径时如果踩到这几条，先看断言名字，不要改断言去迁就实现。

## 提交粒度

一个需求一个提交。`9d0eb5a` 曾把三个缺陷修复、一个新功能、一次文案替换塞进同一个提交，事后回溯「哪个改动对应哪个需求」要翻 diff 才能分清。
