# linux-vps-init

一键初始化 Linux VPS 的 POSIX shell 脚本：**修改主机名**、**写入 SSH 公钥**、**关闭 SSH 密码登录与 root 密码登录**（保留密钥登录）。

- 纯 `sh` 编写，不依赖 bash（Debian/Ubuntu 的 `dash`、Alpine 的 `ash` 均可运行）
- 自动识别主流发行版与 init 系统
- 改前备份、改后校验，失败自动回滚，避免把自己锁在服务器外

## 支持的发行版

Debian、Ubuntu、Alpine、Rocky Linux、AlmaLinux、CentOS、RHEL、Fedora、Oracle Linux、Amazon Linux、Arch Linux、openSUSE、Alibaba Cloud Linux、openEuler、Anolis 等。

自动识别 `systemd` / `OpenRC` / sysvinit。

## 快速开始

```sh
# 1) 交互式：逐项询问主机名、公钥
curl -fsSL https://raw.githubusercontent.com/miuioneplus/linux-vps-init/main/vps-init.sh | sh

# 2) 非交互：改主机名 + 关闭密码登录（使用服务器上已有的公钥）
curl -fsSL https://raw.githubusercontent.com/miuioneplus/linux-vps-init/main/vps-init.sh \
  | sh -s -- -H web01 -y

# 3) 指定公钥，并创建管理员用户 deploy（公钥同时写入 root 和 deploy）
curl -fsSL https://raw.githubusercontent.com/miuioneplus/linux-vps-init/main/vps-init.sh \
  | sh -s -- -H web01 -k "ssh-ed25519 AAAA... me@pc" -u deploy -y

# 4) 只预览，不做任何修改
curl -fsSL https://raw.githubusercontent.com/miuioneplus/linux-vps-init/main/vps-init.sh \
  | sh -s -- -n -H web01 -f /root/id_ed25519.pub
```

也可以下载后本地执行：

```sh
curl -fsSLO https://raw.githubusercontent.com/miuioneplus/linux-vps-init/main/vps-init.sh
chmod +x vps-init.sh
./vps-init.sh
```

## 参数

| 参数 | 说明 |
| --- | --- |
| `-H, --hostname NAME` | 设置主机名（短名或 FQDN） |
| `-k, --key KEY` | 直接给出公钥内容，可重复 |
| `-f, --key-file FILE` | 从文件读取公钥，可重复 |
| `-r, --key-url URL` | 从 URL 拉取公钥，可重复 |
| `-u, --user NAME` | 创建/使用管理员用户（自动加 sudo/wheel，免密 sudo） |
| `-p, --permit-root MOD` | root 登录方式：`yes` / `prohibit-password` / `no`，默认 `prohibit-password` |
| `-y, --yes` | 非交互，自动确认 |
| `-n, --dry-run` | 只打印计划，不做任何修改 |
| `--force` | 未检测到公钥时也强制关闭密码登录（危险） |
| `--no-hostname` | 不修改主机名 |
| `--no-ssh` | 不做 SSH 加固 |
| `-h, --help` | 显示帮助 |

## 做了什么

1. **主机名**：写入 `/etc/hostname`，systemd 用 `hostnamectl`，OpenRC 用 `hostname`，并同步 `/etc/hosts`（不会动 `localhost` 行）。
2. **公钥**：写入目标用户的 `~/.ssh/authorized_keys`，权限 `700/600`、属主修正，SELinux 环境执行 `restorecon`，自动去重。
3. **SSH 加固**：设置
   - `PubkeyAuthentication yes`
   - `PasswordAuthentication no`
   - `PermitEmptyPasswords no`
   - `KbdInteractiveAuthentication no`
   - `PermitRootLogin prohibit-password`
4. **可选管理员**：`-u deploy` 会创建用户、加入 `sudo`/`wheel`、写入公钥、锁定密码并配置 `NOPASSWD` sudo。

## 安全设计

- **没有可用公钥时拒绝关闭密码登录**（除非显式 `--force`）。
- 修改前备份：
  - `/etc/ssh/sshd_config.bak.vps-init.<时间戳>`
  - `/etc/hostname.bak.vps-init.<时间戳>`
  - `/etc/hosts.bak.vps-init.<时间戳>`
- 修改后执行 `sshd -t`（语法）和 `sshd -T`（生效配置）双重校验，失败自动回滚。
- 优先写入 `/etc/ssh/sshd_config.d/00-vps-init.conf`（仅当主配置包含该目录时），同时保证主配置全局生效；不会改动 `Match` 块内的条件配置。
- 执行后请**保持当前 SSH 会话**，另开终端验证密钥登录成功后再断开。

> `sshd -T` 会把 `PermitRootLogin prohibit-password` 规范化显示为 `permitrootlogin without-password`，两者等价。

## 回滚

脚本执行完会打印回滚命令，形如：

```sh
cp -a /etc/ssh/sshd_config.bak.vps-init.<时间戳> /etc/ssh/sshd_config
rm -f /etc/ssh/sshd_config.d/00-vps-init.conf
systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || service ssh restart
```

## 注意

- 本仓库**不包含任何私钥**。公钥可以公开，私钥永远不要提交到仓库。
- `-u` 创建的用户默认 `NOPASSWD` sudo（因为密码被锁定）；如需密码确认，删除 `/etc/sudoers.d/90-vps-init-<用户>` 中的 `NOPASSWD:`。
- 已测试：Debian 13（OpenSSH 10.0）、`sh -n` 语法检查、三种 `PermitRootLogin` 模式。

## License

MIT
