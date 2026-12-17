#!/usr/bin/env bash
# 把中继部署到一台 Linux VPS（需要 root 或 sudo、python3 ≥ 3.8、systemd）。
# 用法：Relay/deploy_relay.sh user@host [ssh 端口]
# 首次部署生成随机口令并打印；之后重复部署保留原口令。云厂商安全组需放行 TCP 47421。
set -euo pipefail
TARGET="${1:?用法: deploy_relay.sh user@host [ssh端口]}"
SSH_PORT="${2:-22}"
DIR="$(cd "$(dirname "$0")" && pwd)"
SSH=(ssh -p "$SSH_PORT" -o ConnectTimeout=10 "$TARGET")
SUDO=""
[[ "${TARGET%%@*}" == "root" ]] || SUDO="sudo"
"${SSH[@]}" "command -v python3 >/dev/null && command -v systemctl >/dev/null" || { echo "ERROR: 目标机缺少 python3 或 systemd" >&2; exit 1; }
scp -P "$SSH_PORT" -q "$DIR/macremote_relay.py" "$DIR/macremote-relay.service" "$TARGET:/tmp/"
"${SSH[@]}" "set -e
$SUDO mkdir -p /opt/macremote-relay /etc/macremote-relay
$SUDO install -m 0755 /tmp/macremote_relay.py /opt/macremote-relay/macremote_relay.py
$SUDO install -m 0644 /tmp/macremote-relay.service /etc/systemd/system/macremote-relay.service
if [ ! -s /etc/macremote-relay/token ]; then python3 -c 'import secrets;print(secrets.token_urlsafe(24))' | $SUDO tee /etc/macremote-relay/token >/dev/null; fi
$SUDO chmod 0644 /etc/macremote-relay/token
$SUDO systemctl daemon-reload
$SUDO systemctl enable --now macremote-relay
$SUDO systemctl restart macremote-relay
sleep 1
$SUDO systemctl is-active macremote-relay
rm -f /tmp/macremote_relay.py /tmp/macremote-relay.service"
echo "=== 部署完成。中继口令（填到 Mac 伴侣程序设置里）："
"${SSH[@]}" "$SUDO cat /etc/macremote-relay/token"
