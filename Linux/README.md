# Linux 运维脚本

本目录收录 Linux 服务器、Docker/LXC 网络及订阅配置相关的管理工具。请按需选择，不需要全部安装。

## 脚本一览

| 脚本 | 用途 | 使用方式 |
| --- | --- | --- |
| [tsm.sh](tsm.sh) | Tailscale 组网管理 | 安装后输入 `tsm` |
| [dc.sh](dc.sh) | Docker 公网连接回程路由管理 | 安装后输入 `dc` |
| [nat](nat) | NAT 端口映射管理 | 安装后输入 `nat` |
| [ds](ds) | Cron 定时任务管理 | 安装后输入 `ds` |
| [alist.sh](alist.sh) | AList 部署与服务管理 | 运行交互菜单 |
| [debian.sh](debian.sh) | Debian 系统初始化 | 一次性执行 |
| [setup_swap.sh](setup_swap.sh) | 创建并配置 2 GB Swap | 一次性执行 |
| [backup.sh](backup.sh) | WebDAV 目录备份 | 安装后输入 `wdb` |
| [sing-box-template.js](sing-box-template.js) | Sub-Store sing-box 模板转换 | 在 Sub-Store 中引用 |

以下命令默认在 root 用户的 Bash 终端执行，需有 `curl`。请先检查源码并确认适用环境；命令中的 `bash -n` 仅检查语法，不代表运行安全。GitHub 直连失败时，可在下载 URL 前添加 `https://gh-proxy.com/`（第三方代理，请自行确认信任）。

## 1. Tailscale 管理工具（tsm）

适用于 Debian / Ubuntu、systemd 环境，支持安装升级、登录、子网路由、出口节点、DNS/SSH、网络诊断、自动更新及软件源代理管理。安装管理工具本身不会修改 Tailscale 或网络设置。

**一键安装：**

```bash
curl -4 -fsSL --connect-timeout 5 --max-time 60 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/tsm.sh -o /root/tsm.sh && bash -n /root/tsm.sh && bash /root/tsm.sh --install && tsm
```

## 2. Docker 公网回程管理（dc）

用于 Docker 主机默认网关指向 sing-box 时的公网回程路由管理。支持 V1（NPM TCP 443 专用回程）和已有 V2（通用连接标记回程）的切换、试运行、自启、日志和清理。当前 V1/检查逻辑针对 LT 网络：本机 `192.168.100.11`、主路由 `192.168.100.1`、旁路由 `192.168.100.21`、接口 `eth0`；其他环境不要直接启用。V2 底层程序需另行安装，本脚本不会自动创建 V2。

**一键安装：**

```bash
curl -4 -fsSL --connect-timeout 5 --max-time 60 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/dc.sh -o /root/dc.sh && bash -n /root/dc.sh && bash /root/dc.sh --install && dc
```

## 3. NAT 端口映射管理（nat）

使用 iptables 管理单端口、端口范围及批量删除规则，支持外部网卡设置和规则持久化。适用于采用 `/etc/network/interfaces`、`vmbr0` 静态桥接配置的 Linux/PVE 主机。默认外部接口为 `enp0s6`，运行前确认实际接口及网络结构；启动菜单即可能写入网络配置。

**一键安装（仅安装命令）：**

```bash
curl -4 -fsSL --connect-timeout 5 --max-time 60 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/nat -o /root/nat && bash -n /root/nat && install -m 0755 /root/nat /usr/local/bin/nat
```

确认环境后输入 `nat` 进入菜单。需要 iptables 和相应的网络管理权限。

## 4. 定时任务管理（ds）

交互式查看、新增、修改、删除当前用户的 Cron 定时任务，并在安装 at 时支持临时任务相关操作。需预先安装并启用 cron；修改或删除前建议备份 `crontab -l`，当前实现可能丢弃原有注释和空行。

**一键安装：**

```bash
curl -4 -fsSL --connect-timeout 5 --max-time 60 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/ds -o /root/ds && bash -n /root/ds && install -m 0755 /root/ds /usr/local/bin/ds
```

安装后输入 `ds`。

## 5. AList 管理（alist.sh）

支持 AList 安装、强制降级、状态查看、服务启停、卸载、密码重置及面板端口修改。当前下载源为第三方 `nuro-hia/nurohia-alist` 的 v3.39.4，安装目录 `/opt/alist`，默认端口 5244；不是官方最新版。密码重置为固定弱密码，请立即修改后再对外开放。

**一键下载并进入管理菜单：**

```bash
curl -4 -fsSL --connect-timeout 5 --max-time 60 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/alist.sh -o /root/alist.sh && bash -n /root/alist.sh && bash /root/alist.sh
```

## 6. Debian 系统初始化（debian.sh）

备份并替换 APT 源为 Debian 官方源，执行系统升级，安装 git/curl/wget/net-tools，并永久开启 IPv4/IPv6 转发。仅用于 Debian；会移走现有第三方软件源，运行前确认 `/etc/apt/sources.list` 存在，并做好系统备份。

**一键执行（会修改系统）：**

```bash
curl -4 -fsSL --connect-timeout 5 --max-time 60 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/debian.sh -o /root/debian.sh && bash -n /root/debian.sh && bash /root/debian.sh
```

## 7. Swap 配置（setup_swap.sh）

创建并启用 `/swapfile`（新建时 2 GB），写入 `/etc/fstab` 并设置 swappiness=20、vfs_cache_pressure=50。适用于允许创建 Swap 的实体机或虚拟机；普通 LXC 容器通常应从宿主机配置 Swap。执行前确认磁盘空间充足。

**一键执行：**

```bash
curl -4 -fsSL --connect-timeout 5 --max-time 60 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/setup_swap.sh -o /root/setup_swap.sh && bash -n /root/setup_swap.sh && bash /root/setup_swap.sh
```

## 8. WebDAV 备份（wdb）

使用 root 在 Bash 终端安装或更新。需要 curl、flock 和常用 Linux 命令。

```bash
(f=$(mktemp) || exit 1; trap 'rm -f "$f"' EXIT; curl -fsSL --retry 2 https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/backup.sh -o "$f" && bash -n "$f" && bash "$f" install)
```

首次安装按提示输入 WebDAV 专用子目录地址、账号、密码、上传模式和本地目录，每行一个绝对路径，空行结束。地址直接填写中文或空格，父目录需已存在。配置仅保存在服务器的 `/etc/webdav-backup/config`（权限 600，明文）。更新保留配置，安装不会触发备份。

- 输入 `wdb` 打开菜单，`wdb config` 重新配置，`wdb check` 检查连接。
- 输入 `wdb run` 立即备份。定时任务可用 `/usr/local/bin/wdb run`，安装时不会自动添加任务。
- 输入 `wdb log` 查看最近 100 行日志，完整日志在 `/var/log/webdav_backup.log`。

压缩模式为每个源目录生成一个 tar.gz，请确保目录名互不相同，且 /etc 所在分区有临时空间。直接上传模式合并各源目录的内容，保留子目录，同路径文件可能覆盖，跳过符号链接。

默认每次新建时间目录，历史备份需自行清理。**只有配置时输入 `DELETE` 才会在每次备份前删除并重建整个目标目录。上传失败也无法恢复旧文件，请仅用于专用备份子目录。**

## 9. sing-box 订阅模板转换（sing-box-template.js）

Sub-Store 文件处理脚本，支持单订阅/组合订阅、`{all}` 节点注入、正则筛选、节点去重、outbounds/endpoints 及分组校验。不是 Linux Shell 脚本，无需在终端安装。

**在 Sub-Store 的文件脚本操作中引用：**

```text
https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/sing-box-template.js#type=组合订阅&name=singbox
```

将 `name=singbox` 修改为实际订阅名称，并按实际类型选择单订阅或组合订阅。

---

sing-box 内核管理工具 `sb.sh` 位于仓库根目录，不在本目录。参见 [仓库首页](../README.md)。

以上说明根据当前仓库源码整理，未在实际服务器执行安装、系统升级或网络变更。
