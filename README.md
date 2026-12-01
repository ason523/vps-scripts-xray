# vps-scripts-xray

sudo bash -c 'cp -f /root/xsetup.sh /root/xsetup.sh.bak 2>/dev/null || true; curl -fsSL "https://raw.githubusercontent.com/ason523/vps-scripts-xray/main/xsetup.sh" -o /tmp/xsetup.new && bash -n /tmp/xsetup.new && mv -f /tmp/xsetup.new /root/xsetup.sh && chmod +x /root/xsetup.sh && bash /root/xsetup.sh'

cat /root/vless.txt
