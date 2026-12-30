#!/bin/bash
# ノートPCからWi-Fiを出し、雀卓を開く。Ctrl+Cで両方とも終わる。ネット接続は不要。
# Wi-Fiの名前とパスワードは、同じフォルダーの wifi.conf で変えられる(例: SSID=jan と PASSWORD=8文字以上)。
cd "$(dirname "$0")" || exit 1
CON=jantaku SSID=jan PASSWORD=
[ -f wifi.conf ] && . ./wifi.conf
command -v nmcli >/dev/null || { echo "nmcli が見つかりません。画面の設定からWi-Fiアクセスポイントをオンにして、python3 server.py を実行してください。"; exit 1; }
if [ -n "$PASSWORD" ] && [ ${#PASSWORD} -lt 8 ]; then echo "パスワードは8文字以上にしてください。"; exit 1; fi
nmcli radio wifi on
if ! nmcli -t -f NAME connection show | grep -qx "$CON"; then
  # 初回だけ。wifi.conf にパスワードがなければ自動で決まり、次からも同じものを使う
  nmcli device wifi hotspot con-name "$CON" ssid "$SSID" band bg ${PASSWORD:+password "$PASSWORD"} >/dev/null || { echo "Wi-Fiを出せませんでした。PCのWi-Fiがアクセスポイントに対応していないかもしれません。"; exit 1; }
fi
nmcli connection modify "$CON" 802-11-wireless.ssid "$SSID" connection.autoconnect no ipv4.method shared ipv4.addresses 10.42.0.1/24 || exit 1
[ -n "$PASSWORD" ] && { nmcli connection modify "$CON" 802-11-wireless-security.key-mgmt wpa-psk 802-11-wireless-security.psk "$PASSWORD" || exit 1; }
nmcli connection up "$CON" >/dev/null || exit 1
trap 'nmcli connection down "$CON" >/dev/null 2>&1; echo "Wi-Fiを止めました。"' EXIT
trap : INT
echo "Wi-Fi「$SSID」を出しています。iPhoneをつないでください(QRはカメラで読めます)。"
nmcli device wifi show-password
systemd-inhibit --what=idle:sleep:handle-lid-switch --who=jantaku --why="対局中" python3 server.py "${1:-8080}"
