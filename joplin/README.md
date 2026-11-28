# Joplin Server 管理工具 v1.0.8

面向 Debian / Ubuntu 的个人自托管与灾难恢复方案。独立于 IP Sync、sing-box 和其他项目。
仅管理本工具全新安装或恢复的实例；不接管已有的自定义 Joplin/PostgreSQL 实例。
当前为初期版本，尚未在真实 Docker 主机完成端到端测试。先在空闲服务器演练，确认备份可以恢复，再投入生产。

## 一键安装

以 root 执行（先下载、检查，再运行，不使用直接 curl | bash）：

```bash
curl -fL --retry 3 https://raw.githubusercontent.com/yeqiu233/config_template/main/joplin/jp.sh -o /tmp/jp.sh
bash -n /tmp/jp.sh
install -m 0755 /tmp/jp.sh /usr/local/bin/jp
jp install
```

**前置要求：请自行安装 Docker Engine 和 Docker Compose V2，并确保 Docker 服务已经运行。** 脚本只检查 Docker、Compose V2 和 Docker 服务可用性；缺失或不可用时直接提示退出，不安装、升级、启动、重启 Docker，不修改 Docker 软件源或服务配置。仅按需安装 ca-certificates、curl、openssl、age、rclone、python3、util-linux 等管理与备份依赖。新服务器迁移恢复同样适用。首次部署将拉取官方 joplin/server（可指定版本标签）和 postgres:16，并锁定实际镜像 digest，禁止未经管理的跨主版本升级。需支持 Docker、systemd、APT，镜像须支持服务器的 CPU 架构。

输入访问域名（例如 joplin.example.com），自动补全 https://，支持 joplin.example.com:4443；如确实使用 HTTP，可显式输入 http://joplin.example.com。随后输入监听 IPv4 和宿主机端口。默认绑定 0.0.0.0:30001（全 IPv4 网卡，安装与恢复均适配 NPM）。可按需填写 NPM 可达的宿主机内网 IP。使用全网卡监听时需确认已在防火墙限制直连（Docker 端口发布可能绕过普通 UFW 规则，需核查实际 Docker 防火墙规则）。禁止将数据库端口暴露到公网。

NPM 代理：外部域名、HTTP 上游、Joplin 宿主机内网 IP、配置的宿主端口。SSL 选择证书并启用 Force SSL。Advanced 可按需配置 client_max_body_size 200m; proxy_read_timeout 300s; proxy_send_timeout 300s;。APP_BASE_URL 必须与客户端地址完全一致（含非标准端口）。工具只支持域名或 IPv4 根路径，不支持 URL 子路径和 IPv6。

首次访问前配置 HTTPS，管理员 admin@localhost，初始密码 admin（仅全新安装，官方登录邮箱是 admin@localhost，不是单独的 admin；旧版安装可能使用生成的密码）。登录后立刻修改密码、创建普通用户、确认管理员默认密码不再可用。不要公开未初始化的服务。客户端同步目标选择 Joplin Server。使用新用户测试后再迁移已有笔记。

## 目录与运行机制

| 路径 | 用途 |
|---|---|
| /usr/local/bin/jp | 管理命令 |
| /opt/joplin/compose.yaml | 生成的 Compose 配置 |
| /opt/joplin/.env | 私有配置、固定镜像、数据库密码 |
| /opt/joplin/data/postgres | PostgreSQL 16 持久化数据 |
| /opt/joplin/backup | 加密备份文件 |
| /opt/joplin/key/identity.txt | age 私钥（必须独立离线保存） |
| /etc/joplin-manager | rclone 配置、冻结标记、锁 |
| joplin-backup.timer | systemd 定时器 |

Compose 服务名仍为 db、app，容器固定名称 PostgreSQL16、joplin-server；两者加入固定名称 joplin-network 的 bridge 网络（Compose 内部服务名 db、app 保持不变）；内部 Joplin 端口 22300，宿主端口默认 30001。不修改其他 Compose 项目，不暴露数据库端口。使用默认数据库存储方式，笔记、附件、用户及共享等服务端数据都在数据库内。不能直接用于已自定义 Filesystem/S3 存储的实例；额外存储、证书、反代、DNS、客户端本地资料均需分别备份。

## 备份与异地存储

1. 安装后先把 /opt/joplin/key/identity.txt 的 age 私钥安全复制到至少两个独立位置，如离线设备和密码管理器。**私钥丢失时无法解密任何备份。** 不要发送到公开仓库，也不要与备份放在同一个 WebDAV 目录。rclone 登录凭据另行保管。
2. 执行 jp remote-config，按 rclone config 菜单新建 remote，例如名称 webdav、类型 webdav，配置 HTTPS 地址、服务类型、用户与密码。回到脚本时填写 webdav:joplin-backups（建议每个独立 Joplin 实例使用不同目录）。也支持其他 rclone 后端。
3. 执行 jp backup；本地备份后上传，重新读取整个远端文件并比较 SHA256。上传失败保留本地新旧文件及已有远端备份，命令报错，后续定时任务或 jp sync 重试。仅在新备份完整校验成功后清理旧文件。没有配置异地目录时仅生成本地备份，不能防整机丢失。
4. jp timer hourly（默认）或 jp timer daily。通过 jp status、journalctl -u joplin-backup.service -n 100 --no-pager、jp remote-list 检查最后成功时间和异地文件。定期检查远端真实可读，不要仅依赖历史上传凭据。
5. 至少做一次独立恢复演练：jp test /opt/joplin/backup/文件名.tar.gz.age。最好在另一台服务器从 WebDAV 下载后，用离线私钥演练。演练将实际导入隔离的 PostgreSQL，检查 items 表；不等于验证完整客户端同步。再使用独立测试实例核对登录、笔记与附件。

每个归档含 database.dump、.env、compose.yaml、manifest、SHA256SUMS，采用 pg_dump -Fc 在线一致性逻辑备份、age 公钥加密；不复制运行中的 PostgreSQL 数据目录。上传仅加密归档，不上传解密密钥。备份临时目录仅 root 可读，正常退出会清理；异常断电可能残留 .work.*，检查没有运行任务后再手工清理。

V1.0.6 固定保留策略：正常情况下，本地 /opt/joplin/backup 和已配置的 WebDAV 独占备份目录各只保留最新一份完整加密备份。每小时自动备份、每天自动备份、手动备份和迁移冻结备份使用相同策略。未配置异地时，新备份生成、加密验证并落盘后才清理本地旧备份。配置异地时，先生成新备份，上传并完整回读 SHA256 校验，确认新备份在远端可见，再删除远端旧备份，最后清理本地旧备份。只清理当前独占目录内符合本工具标准命名的备份文件，不删除目录、密钥、数据库或其他文件。旧版已登记迁移的本地备份目录中的旧副本也会在成功后清理；未登记的目录不会触碰。

任何生成、上传、验证、远端列表读取或清理失败均报错；新旧文件可能暂时共存以保障可恢复性。恢复后重新备份成功或执行 jp sync 重试。若发现时间晚于当前备份的文件，拒绝清理，请检查系统时钟及是否使用了旧服务器或错误的远端目录。jp prune（菜单 22）手动验证最新归档并执行同样的保留策略；不再按天数保留。下载、验证、恢复本身不主动删除备份，避免恢复过程中丢失原始归档。

仅保留一份无法应对误删、数据逻辑损坏或错误同步已被写入最新备份的情况，也无法长期回退升级前版本。重要升级或迁移前请额外将加密归档离线复制到不受本工具清理的目录。注意 WebDAV 服务端回收站或版本历史可能仍保有已删除文件，本工具不清理服务端回收站。

## 计划迁移（源主机正常）

先让所有客户端同步完成，电脑下载全部附件并导出 JEX，备份本地 profile（正常关闭 Joplin 后复制），暂停所有设备同步。
源主机执行：

```bash
jp freeze
jp remote-list
```

freeze 停止应用、保留数据库运行，生成最终完整备份并尝试上传；同时冻结普通启动与定时备份。核对最终备份确实存在并可下载；若远端失败，执行 jp sync 或安全地复制本地加密归档，绝不能先销毁源主机。

新服务器安装 jp 命令（不要执行 jp install 初始化空实例），然后：

```bash
jp setup
jp key-import /安全位置/identity.txt
jp remote-config
jp remote-list
jp download joplin-实际文件名.tar.gz.age
jp test /opt/joplin/backup/joplin-实际文件名.tar.gz.age
jp restore /opt/joplin/backup/joplin-实际文件名.tar.gz.age
```

恢复默认采用备份内的 Joplin/PG 镜像 digest，允许调整域名、绑定 IP、宿主端口；恢复时直接输入新域名即可自动补全 HTTPS，回车则保留原完整地址；迁移时默认 0.0.0.0:30001，保留数据库中的所有现有账号和密码。只允许 /opt/joplin 不存在或仅含 key、backup 目录、没有已有 Compose 容器且没有冻结标记的目标，绝不覆盖现有实例。恢复前验证 age 认证、归档结构及校验和，pg_restore 使用单事务及遇错停止。恢复后先保持 Joplin 停止。确认旧主不可能重新对外写入，且客户端已有独立备份，再执行：

```bash
jp activate
jp status
jp backup
```

调整 NPM、DNS 或 Cloudflare，使用原域名可减少客户端配置变化。先测试 HTTPS、管理员登录、普通用户账号、笔记数量、附件抽查，再恢复单个已备份的客户端同步，确认无异常后逐台恢复。迁移完毕且确认新机备份可恢复前，保留旧主数据并保持冻结。防止两个实例同时写入。

## 故障恢复（旧主失联）

使用独立设备保存的 age 私钥和异地目录凭据，从 WebDAV 下载最近一次确认完整的加密备份（也可通过浏览器或其他工具下载后放到安全路径），执行上述新服务器恢复流程。如果没有可靠办法确认旧主彻底停写，先隔离旧主的网络入口并阻止其恢复后重新提供服务。不要仅以 ping 不通判断旧主已停止。

与计划迁移不同，备份可能早于最近一次同步。未备份的服务端更新有丢失风险；每小时成功备份并上传且没有中断时，理论恢复点约一小时，实际取决于最后成功的备份。客户端可能有更新副本，但同步不是无条件合并：恢复旧服务器状态可能触发删除或冲突。**先离线保存各客户端 JEX 与 profile，再进行同步。** 不盲目点击清除本地数据、强制同步或关闭故障保护。必要时将较新的 JEX 导入独立测试 profile，人工核对、合并差异后再上线；保留原始备份。服务端备份不是客户端未同步资料的备份。

如果原主恢复，不直接启动或合并两个数据库。保持旧主隔离，提取任何有价值的差异、核对后再重新建立备用环境。

## 升级与回退

- jp update-app：显式选择官方标签，锁定新 digest，停止应用、完整备份后升级。数据库可能发生 schema 迁移。失败不自动降级，冻结并停止应用，须从升级前备份恢复。
- jp update-db：仅拉取 postgres:16 并确认主版本，备份后更新小版本；绝不自动升级到 17/18。跨主版本迁移应单独用 pg_dump/pg_restore 规划，当前脚本仅支持 PG16。
- 不要用 Watchtower 等工具自动升级这些容器；不手工执行 docker compose down -v、不删 PG_VERSION、不将新主版本直接挂在旧数据目录。
- 若恢复或升级失败，脚本保留目录和冻结标记。查看 jp logs、Docker 数据库日志、备份状态，保存现场。建议在另一台空服务器恢复升级前归档；若必须在同一主机恢复，先停止原 Compose 项目、归档整个 /opt/joplin 和状态目录，确认无原容器/网络与端口冲突后再建立空目标。不要删除原数据或自行清除 in-progress 标记来强制启动。
- 逻辑备份理论上可迁往其他 CPU 架构，但脚本按原镜像 digest 拉取：如果对应架构不支持或旧镜像已下架，须人工准备兼容镜像并验证，脚本不会擅自换版本。建议对关键历史版本额外离线保存镜像。

## 从 V1.0.3 及更早版本升级

更新管理脚本（不需要重新安装 Docker 或 Joplin）：

```bash
curl -fL --retry 3 https://raw.githubusercontent.com/yeqiu233/config_template/main/joplin/jp.sh -o /tmp/jp.sh && bash -n /tmp/jp.sh && install -m 755 /tmp/jp.sh /usr/local/bin/jp
jp upgrade-layout
```

也可在菜单选择 23 更新部署参数。升级过程中首先复制旧位置的 age 私钥与加密备份，原文件保留；存在同名但内容不一致的文件时拒绝覆盖。旧版备份（含 V1.0.3）的 Compose 模板与初始随机密码仍兼容验证和恢复。迁移时使用新的 joplin-network 网络；如网络名称已被其他项目占用，脚本拒绝操作，不会自动删除其他网络。旧默认网络可能保留，可确认无容器连接后自行清理。脚本在停应用、完成一次备份之后，更新容器名称、网络名称及宿主端口，继续使用原数据库目录及数据库镜像，不修改已存在的管理员/普通用户密码。更新完成后将 NPM 上游端口调整为 30001（或实际输入端口）。更新存在短暂停机；故障时保持冻结并保留原配置和备份。V1.0.6 在成功备份后自动执行单份保留策略；如果需要保留迁移前历史，请事先复制到其他独立目录。

## 一键卸载（保留管理脚本）

运行 jp uninstall，或菜单 24。两种模式均先确认，再停止自动备份任务、停止并删除本工具管理的 Joplin/PostgreSQL 容器，移除无其他容器使用的专用网络，删除数据库持久化数据及部署配置。仅识别本工具的 Compose 模板、项目标签及工作目录；同名资源属于其他项目、其他容器绑定相关目录或检测到独立挂载点时拒绝自动清理。卸载不会删除其他容器、Docker/Compose、镜像缓存、NPM、DNS 或 WebDAV 远端文件，不执行全局 prune。

- 模式 1：保留 /opt/joplin/backup、/opt/joplin/key 和旧版备份及必要的旧私钥，删除服务、数据库、部署配置和 WebDAV 本地配置。输入 YES 确认。恢复时重新配置 WebDAV。
- 模式 2：彻底清理 /opt/joplin、旧版 /var/backups/joplin、本地解密私钥、备份、WebDAV 本地凭据、冻结状态、定时任务等。必须输入 DELETE JOPLIN 确认。远端加密备份不会被删除，若没有独立保存私钥则无法解密。执行前务必在其他设备验证备份及私钥，或明确不再需要数据。

两种模式均保留 /usr/local/bin/jp，及 /etc/joplin-manager/operation.lock（用于避免并发操作）。镜像缓存保留，避免影响使用相同 PostgreSQL 镜像的其他项目。清理结束后可再次运行 jp install；如果保留了原备份，应使用 jp restore 而非初始化空实例。卸载期间出现错误会保留冻结标记和未删除数据，请检查错误后重试，不手工强制清除保护。

## 命令

运行 jp 进入中文菜单；jp help 查看命令。V1.0.5 优化为分区式终端管理面板，顶部展示本地 Docker 容器状态、监听地址、访问地址、自动备份周期、异地配置、私钥及最近备份信息。不自动进行远程版本检查或 WebDAV 连接测试，避免菜单卡顿；容器运行状态不等同于 HTTPS 服务健康，上传标记不等同于当前远端文件可用。宽终端双列、窄终端单列，支持 NO_COLOR 环境变量关闭颜色。原菜单 00–23 的编号及命令映射保持不变，V1.0.7 新增 24 卸载程序，操作结束后按回车返回。仅更新管理脚本无需重建容器或改变数据库。

```bash
curl -fL --retry 3 https://raw.githubusercontent.com/yeqiu233/config_template/main/joplin/jp.sh -o /tmp/jp.sh && bash -n /tmp/jp.sh && install -m 755 /tmp/jp.sh /usr/local/bin/jp && jp
```

常用：

```bash
jp status
jp backup
jp sync
jp remote-list
jp verify /path/backup.tar.gz.age
jp test /path/backup.tar.gz.age
jp freeze
jp restore /path/backup.tar.gz.age
jp activate
jp timer hourly
jp timer-off
jp prune
jp update-app
jp update-db
jp upgrade-layout
jp uninstall
jp logs
```

verify/test/restore 可额外传入指定 age 私钥路径。恢复导入原私钥时若目标已有不同私钥将拒绝覆盖。初次上线、每次升级、每次迁移都应验证备份并做实际恢复演练。无自动故障切换，不承诺零停机、零丢失；安全边界是最后成功的异地备份加客户端独立备份。

## 参考

- https://github.com/laurent22/joplin/blob/dev/packages/server/README.md
- https://github.com/laurent22/joplin/blob/dev/docker-compose.server.yml
- https://www.postgresql.org/docs/16/app-pgdump.html
- https://www.postgresql.org/docs/16/app-pgrestore.html
- https://github.com/FiloSottile/age
- https://rclone.org/webdav/
