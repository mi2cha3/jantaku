#!/bin/bash
# ノートPCからWi-Fiを出し、雀卓を開く。Ctrl+Cで両方とも終わる。ネット接続は不要。
cd "$(dirname "$0")" || exit 1
NAME=jantaku
command -v nmcli >/dev/null || { echo "nmcli が見つかりません。画面の設定からWi-Fiアクセスポイントをオンにして、python3 server.py を実行してください。"; exit 1; }
nmcli radio wifi on
if nmcli -t -f NAME connection show | grep -qx "$NAME"; then
  nmcli connection up "$NAME" >/dev/null || exit 1
else
  # 初回だけ。パスワードは自動で決まり、次からも同じものを使う
  nmcli device wifi hotspot con-name "$NAME" ssid "$NAME" band bg >/dev/null || { echo "Wi-Fiを出せませんでした。PCのWi-Fiがアクセスポイントに対応していないかもしれません。"; exit 1; }
  nmcli connection modify "$NAME" connection.autoconnect no ipv4.method shared ipv4.addresses 10.42.0.1/24
  nmcli connection up "$NAME" >/dev/null
fi
trap 'nmcli connection down "$NAME" >/dev/null 2>&1; echo "Wi-Fiを止めました。"' EXIT
trap : INT
echo "Wi-Fiを出しています。iPhoneをこのWi-Fiにつないでください(QRはカメラで読めます)。"
nmcli device wifi show-password
systemd-inhibit --what=idle:sleep:handle-lid-switch --who=jantaku --why="対局中" python3 server.py "${1:-8080}"
