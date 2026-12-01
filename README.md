TarttNet 使用说明
=================

TarttNet 为 Debian 13 amd64、以 systemd 启动的 VPS 安装 sing-box。
VLESS REALITY Vision 使用 IPv4 TCP/443。Hysteria2 使用 IPv4 UDP/443，
其证书由 Let’s Encrypt 签发，客户端保留证书验证。两种协议使用独立凭据。

## 在 VPS 上一键安装

通过 SSH 登录 Debian 13 amd64 VPS。先确认节点域名的 A 记录只指向本机公网 IPv4，Cloudflare 设置为 DNS only（灰云），并移除该节点域名的 AAAA 记录。云安全组和本机防火墙都要放行 TCP/443 和 UDP/443，并保留 SSH 访问。脚本需要这两个 443 端口可用。

使用有 sudo 权限的账号，在 VPS 终端运行以下命令。脚本从公开仓库的固定版本下载，无需登录 GitHub。已用 root 登录时，可省略命令中的 sudo。

```bash
curl -fsSL 'https://raw.githubusercontent.com/luckspro/tarttnet/4e56ad7c11f9c340d2b12e22c09bd4cac43da594/tarttnet.sh' -o ~/tarttnet.sh && bash -n ~/tarttnet.sh && sudo bash ~/tarttnet.sh install
```

按提示填写实际节点域名、选择证书验证方式并输入联系邮箱。选择 DNS-01 时，在终端提示处输入 Cloudflare token。选择 HTTP-01 时，公网 TCP/80 在签发和续期时均须可达，且本机端口可供 Certbot 使用。

安装成功后运行以下命令。将输出的两条链接分别导入客户端，在 VPS 外测试连接。链接含节点凭据，请私下保存。

```bash
sudo bash ~/tarttnet.sh links
```

方式一 · Cloudflare DNS-01
--------------------------

在 Cloudflare 创建自定义 API token。权限只选 Zone → DNS → Edit，
资源只包含节点所属的单个区域。此权限按区域授予。Certbot 用它创建和
清理 _acme-challenge 的临时 TXT 记录。脚本不会改动邮件相关 DNS 记录。

```bash
sudo bash ~/tarttnet.sh install --domain node.example.com --acme dns \
  --email admin@example.com
```

终端提示时输入 token，输入不会回显。自动化可以加上
--token-file /root/cloudflare-token。源文件须由 root 拥有、权限 600 或
400，内容为单行原始 token。脚本将续期用的凭据保存在
/etc/tarttnet/cloudflare.ini（权限 600）。

方式二 · HTTP-01
----------------

```bash
sudo bash ~/tarttnet.sh install --domain node.example.com --acme http \
  --email admin@example.com
```

Certbot 在签发和续期期间临时使用 TCP/80。端口已占用时请选 DNS-01。
默认 --acme auto 会优先使用指定的 token 文件，交互运行时提示选择，
无终端且未提供 token 文件时选择 HTTP-01。

两种方式都可加 --ipv4 指定 VPS 公网地址。省略时通过 api.ipify.org
检测 VPS 的出口 IPv4。REALITY 握手域名默认是 www.microsoft.com，
可用 --reality-host 指定。安装会先验证该域名的 IPv4 TLS 1.3 握手。

链接、状态和续期
----------------

```bash
sudo bash ~/tarttnet.sh links
sudo bash ~/tarttnet.sh status
```

链接文件是 /etc/tarttnet/links.txt（root 所有，权限 600）。安装时
只提示文件位置。查看命令会在当前终端显示带凭据的两条链接。导入支持
对应协议的客户端后，从 VPS 外分别测试 VLESS REALITY 和 Hysteria2。

```bash
sudo journalctl -u tarttnet.service -n 50 --no-pager
sudo journalctl -u tarttnet-renew.service -n 50 --no-pager
sudo systemctl list-timers tarttnet-renew.timer
```

TarttNet 使用独立的证书目录和续期计时器。成功续期后，部署钩子重启
TarttNet 服务以使用新证书。可用下列命令测试续期挑战：

```bash
sudo certbot renew --dry-run --config /dev/null \
  --config-dir /etc/tarttnet/acme --work-dir /etc/tarttnet/acme-work \
  --logs-dir /etc/tarttnet/acme-logs --cert-name node
```

更新与回滚
----------

```bash
sudo bash ~/tarttnet.sh update
sudo bash ~/tarttnet.sh rollback
```

安装和更新从 SagerNet GitHub 官方最新稳定发行版获取 Linux amd64 资产，
核对发行 API 提供的 SHA-256 和二进制版本，再运行 sing-box check。
更新会切换二进制并重启服务。若配置校验失败，旧进程继续运行。若切换后
监听检查失败，脚本恢复旧二进制并尝试重启。rollback 切换到上一次运行
的版本。节点凭据和证书不随二进制切换。

安装失败时会清理由本次创建的 TarttNet 文件和服务。已安装的 Debian
依赖包保留，已签发的证书不会向 CA 发起撤销。脚本不会执行系统全量升级，
也不会重启 SSH，或写入主机防火墙、云安全组和系统 IPv6 设置。

验证范围
--------

已通过 bash -n、官方 sing-box 1.14.6 的配置校验和本机回环连接测试。
回环测试从生成的链接提取客户端参数，分别通过两种协议转发 HTTP 请求。
Hysteria2 测试使用本地显式信任的测试证书并开启证书验证。
Debian 13 VPS 上的 systemd、公开端口和生产 ACME 签发需要实机验证。

官方参考
--------

sing-box 官方发行版
https://github.com/SagerNet/sing-box/releases/latest
sing-box VLESS、Hysteria2 和 TLS 配置
https://sing-box.sagernet.org/configuration/inbound/vless/
https://sing-box.sagernet.org/configuration/inbound/hysteria2/
https://sing-box.sagernet.org/configuration/shared/tls/
VLESS 分享链接提案和 Hysteria2 官方 URI 规范
https://github.com/XTLS/Xray-core/discussions/716
https://v2.hysteria.network/docs/developers/URI-Scheme/
Let’s Encrypt 挑战类型与 Certbot Cloudflare 插件
https://letsencrypt.org/docs/challenge-types/
https://certbot-dns-cloudflare.readthedocs.io/en/stable/
Cloudflare DNS only
https://developers.cloudflare.com/dns/proxy-status/
