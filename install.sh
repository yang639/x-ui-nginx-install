#!/bin/bash

set -Eeuo pipefail

# 颜色
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

fail() {
    echo -e "${RED}[错误] $*${NC}" >&2
    exit 1
}
trap 'fail "第 $LINENO 行执行失败（退出码 $?），请检查上方报错。"' ERR
[[ $EUID == 0 ]] || fail "请使用 root 运行"
[[ -d /run/systemd/system ]] || fail "需要 systemd"
exec 9>/run/x-ui-nginx-install.lock
flock -n 9 || fail "已有安装任务正在运行"

gen_uuid() {
    cat /proc/sys/kernel/random/uuid
}

gen_port() {
    local p hex
    for _ in {1..100}; do
        p=$(shuf -i 10000-65535 -n 1)
        [[ $p != "${XRAY_PORT:-}" ]] || continue
        printf -v hex '%04X' "$p"
        if ! awk -v p=":$hex" '$2 ~ p"$" {found=1} END {exit !found}' /proc/net/tcp /proc/net/tcp6; then
            echo "$p"
            return
        fi
    done
    fail "找不到空闲端口"
}

gen_pass() {
    od -An -N12 -tx1 /dev/urandom | tr -d ' \n'
}

clear || true
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}   x-ui + Nginx + SSL 一键安装脚本${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""

# 绑定域名
read -r -p "绑定域名：" DOMAIN

if [ -z "$DOMAIN" ]; then
    echo -e "${RED}[错误] 域名不能为空，请重新运行脚本。${NC}"
    exit 1
fi

# 检查是否已安装
if [ -f /etc/x-ui/.installed ]; then
    echo -e "${RED}[错误] 检测到已安装 (${NC}/etc/x-ui/.installed${RED})${NC}"
    echo -e "${RED}       重复运行会覆盖证书和破坏数据库。${NC}"
    exit 1
fi

DOMAIN=${DOMAIN,,}
[[ ${#DOMAIN} -le 253 && $DOMAIN =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || fail "域名格式错误"
case ${1:-} in
    --resume)
        # 只恢复已部署证书但未写入完成标记的安装，不重建任何服务。
        conf=/etc/nginx/conf.d/x-ui.conf
        for file in "$conf" /etc/x-ui/{x-ui.conf,x-ui.db,server.crt,server.key} \
            /etc/x-ui-server/server.conf /root/.acme.sh/acme.sh; do
            [[ -s $file ]] || fail "无法继续，缺少 $file"
        done
        grep -Fxq "        server_name $DOMAIN;" "$conf" || fail "域名与原安装不一致"
        XUI_PATH=$(awk '$1=="location" && $2=="=" && $3 ~ /-xui$/ {print substr($3,2)}' "$conf")
        SPLIT_PATH=$(awk '$1=="location" && $2=="=" && $3 ~ /^\/[a-f0-9-]+$/ {print substr($3,2)}' "$conf")
        XUI_PORT=$(sed -n 's/^listen = 127\.0\.0\.1:\([0-9]*\)$/\1/p' /etc/x-ui/x-ui.conf)
        XRAY_PORT=$(awk -F '[:;]' '/proxy_pass http:\/\// {print $3; exit}' "$conf")
        [[ $XUI_PATH =~ ^[a-f0-9-]{36}-xui$ && $SPLIT_PATH =~ ^[a-f0-9-]{36}$ &&
           $XUI_PORT =~ ^[0-9]{5}$ && $XRAY_PORT =~ ^[0-9]{5}$ ]] || fail "原安装配置不匹配"
        read -r -p "原安装输出的 x-ui 账号：" XUI_USER
        read -rs -p "原安装输出的 x-ui 密码：" XUI_PASS
        echo
        [[ $XUI_USER =~ ^[a-f0-9]{24}$ && $XUI_PASS =~ ^[a-f0-9]{24}$ ]] || fail "请输入原脚本生成的账号密码"
        nginx -t
        ;;
    '') ;;
    *) fail "未知参数 $1" ;;
esac

if [[ ${1:-} != --resume ]]; then
for existing in /etc/{x-ui,x-ui-server} /usr/local/{x-ui,x-ui-server} /usr/bin/x-ui \
    /{etc,lib,usr/lib}/systemd/system/x-ui{,-server}.service \
    /etc/nginx/conf.d/x-ui.conf /var/www/x-ui /root/.acme.sh /usr/local/bin/acme.sh; do
    [[ ! -e $existing && ! -L $existing ]] || fail "检测到已有文件或目录 $existing，停止安装以保护数据"
done

# 自动生成随机配置
SPLIT_PATH=$(gen_uuid)       # 分流路径
XRAY_PORT=$(gen_port)        # Xray 端口
XUI_PATH="$(gen_uuid)-xui"   # x-ui 路径
XUI_PORT=$(gen_port)         # x-ui 监听端口
XUI_USER=$(gen_pass)         # x-ui 账号
XUI_PASS=$(gen_pass)         # x-ui 密码

echo ""
echo -e "${YELLOW}[信息] 域名:       ${DOMAIN}${NC}"
echo -e "${YELLOW}[信息] 分流路径:   /${SPLIT_PATH}${NC}"
echo -e "${YELLOW}[信息] Xray 端口:   ${XRAY_PORT}${NC}"
echo -e "${YELLOW}[信息] x-ui 路径:   /${XUI_PATH}${NC}"
echo -e "${YELLOW}[信息] x-ui 端口:   ${XUI_PORT}${NC}"
echo -e "${YELLOW}[信息] x-ui 账号:   ${XUI_USER}${NC}"
echo -e "${YELLOW}[信息] x-ui 密码:   ${XUI_PASS}${NC}"
echo ""

# 1. 更新包列表并安装 curl
echo -e "${YELLOW}[1/8] 更新包列表并安装 curl...${NC}"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
apt-get update
apt-get install -y curl ca-certificates openssl python3 cron tar
fi
export DOMAIN SPLIT_PATH XRAY_PORT XUI_PORT
export PANEL="http://127.0.0.1:$XUI_PORT"
export TMP_XUI
TMP_XUI=$(mktemp -d)
trap 'rm -f "$TMP_XUI"/{panel.sh,server.sh,setup.py,node,uuid,acme.sh,cookies}; rmdir "$TMP_XUI"' EXIT

if [[ ${1:-} != --resume ]]; then
echo -e "${YELLOW}[2/8] 安装 x-ui...${NC}"
# 固定已核对的官方版本。预置监听配置，避免首次启动暴露默认端口。
UPSTREAM=https://raw.githubusercontent.com/vaxilu/x-ui/67e539adfbaa31b12077003aa67a8b8c413aabd6
curl -fsSL --retry 3 "$UPSTREAM/install-panel.sh" -o "$TMP_XUI/panel.sh"
curl -fsSL --retry 3 "$UPSTREAM/install-server.sh" -o "$TMP_XUI/server.sh"
install -d -m 700 /etc/x-ui
printf '[web]\nlisten = 127.0.0.1:%s\n[database]\ntype = sqlite\npath = x-ui.db\n' \
    "$XUI_PORT" > /etc/x-ui/x-ui.conf
bash "$TMP_XUI/panel.sh" 1.0.2 </dev/null
fi

echo -e "${YELLOW}[*] 配置 x-ui 面板...${NC}"
cat > "$TMP_XUI/setup.py" <<'PY'
import base64, http.client, json, os, socket, ssl, sys, time
from pathlib import Path
from urllib import request, error

env = os.environ
tmp = Path(env["TMP_XUI"])
domain = env["DOMAIN"]
port = int(env["XRAY_PORT"])
path = "/" + env["SPLIT_PATH"]
opener = request.build_opener(request.ProxyHandler({}))
token = ""

def api(route, body=None, method=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    data = None if body is None else json.dumps(body).encode()
    req = request.Request(env["PANEL"] + "/api" + route, data, headers, method=method)
    try:
        with opener.open(req, timeout=25) as res:
            return json.load(res)["data"]
    except error.HTTPError as exc:
        sys.exit(f"面板接口 {route} 失败，HTTP {exc.code} {exc.read(512).decode(errors='replace')}")

def login(name):
    return api("/login", dict(username=name, password=env["XUI_PASS"]))["token"]

def websocket():
    with socket.create_connection(("127.0.0.1", 443), timeout=5) as raw:
        with ssl.create_default_context().wrap_socket(raw, server_hostname=domain) as s:
            key = base64.b64encode(os.urandom(16)).decode()
            s.sendall((f"GET {path} HTTP/1.1\r\nHost: {domain}\r\nUpgrade: websocket\r\n"
                       f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                       "Sec-WebSocket-Version: 13\r\n\r\n").encode())
            res = http.client.HTTPResponse(s)
            res.begin()
            if res.status != 101:
                sys.exit(f"TLS WebSocket 握手失败，HTTP {res.status}")

if sys.argv[1] == "create":
    token = login("admin")
    uid = api("/me")["id"]
    api(f"/users/{uid}", dict(username=env["XUI_USER"], password=env["XUI_PASS"],
                             role="admin", enabled=True), "PUT")
    token = login(env["XUI_USER"])
    version = api("/cores/xray/versions")["latest"]
    group = api("/groups", dict(name="本机"))["id"]
    plan = api("/plans", dict(name="默认", group_ids=[group], traffic_reset="never"))["id"]
    user = api("/users", dict(username="vmess-local", role="user", enabled=True, plan_id=plan))
    if user["status"] != "active" or not user["uuid"]:
        sys.exit("VMess 用户未激活")
    (tmp / "uuid").write_text(user["uuid"])
    inbound = dict(enabled=True, listen="127.0.0.1", port=port, protocol="vmess",
                   core="xray", transport=dict(type="ws", path=path), security=dict(type="none"))
    node = api("/nodes", dict(name="本机", address=domain, group_ids=[group],
                              xray_version=version, inbounds=[inbound]))
    if node["install_version"] != "1.0.2":
        sys.exit("面板与节点版本不一致")
    (tmp / "node").write_text(str(node["id"]))
    print(node["token"])
elif sys.argv[1] == "resume":
    token = login(env["XUI_USER"])
    users = api("/users?q=vmess-local")["items"]
    user, = [u for u in users if u["username"] == "vmess-local" and u["status"] == "active"]
    node, = [n for n in api("/nodes") if n["name"] == "本机" and n["address"] == domain]
    route = "/nodes/" + str(node["id"])
    if not any(i["enabled"] and i["protocol"] == "vmess" and i["port"] == port
               and i["transport"].get("path") == path for i in api(route + "/inbounds")):
        sys.exit("找不到原 VMess 入站，停止恢复")
    (tmp / "node").write_text(str(node["id"]))
    (tmp / "uuid").write_text(user["uuid"])
elif sys.argv[1] == "link":
    config = dict(v="2", ps=domain, add=domain, port=443, id=(tmp / "uuid").read_text(),
                  aid="0", scy="auto", net="ws", type="none", host=domain, path=path,
                  tls="tls", sni=domain)
    print("vmess://" + base64.b64encode(json.dumps(config).encode()).decode())
else:
    token = login(env["XUI_USER"])
    route = "/nodes/" + (tmp / "node").read_text()
    for _ in range(90):
        node = api(route)
        for core in node["cores"]:
            if core["core"] == "xray" and core["errors"]:
                sys.exit(f"Xray 入站错误 {core['errors']}")
            if (node["online"] and core["core"] == "xray" and core["online"]
                    and core["version"] == node["xray_version"]):
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=2):
                        pass
                except OSError:
                    continue
                if sys.argv[1] == "final":
                    websocket()
                sys.exit(0)
        time.sleep(2)
    sys.exit("本机节点或 Xray 未就绪，请查看 journalctl -u x-ui-server -n 50")
PY

wait_panel() {
    for _ in {1..30}; do
        if curl -fs --noproxy '*' --max-time 2 "$PANEL/" >/dev/null; then return; fi
        sleep 1
    done
    fail "面板未就绪，请查看 journalctl -u x-ui -n 50"
}
wait_panel
if [[ ${1:-} == --resume ]]; then
    XUI_USER="$XUI_USER" XUI_PASS="$XUI_PASS" python3 "$TMP_XUI/setup.py" resume
else
/usr/local/x-ui/x-ui reset-password -input <<<"$XUI_PASS"
NODE_TOKEN=$(XUI_USER="$XUI_USER" XUI_PASS="$XUI_PASS" python3 "$TMP_XUI/setup.py" create)
echo -e "${YELLOW}[信息] 安装本机节点及 Xray...${NC}"
# 通过标准输入传入参数，避免节点令牌出现在进程命令行。
{ printf 'set -- %q %q %q\n' "$PANEL" "$NODE_TOKEN" 1.0.2; cat "$TMP_XUI/server.sh"; } | bash
unset NODE_TOKEN
XUI_USER="$XUI_USER" XUI_PASS="$XUI_PASS" python3 "$TMP_XUI/setup.py" check

# 3. 安装 nginx
echo -e "${YELLOW}[3/8] 安装 nginx...${NC}"
apt-get install nginx -y

# 创建伪装网盘登录页面
echo -e "${YELLOW}[*] 创建伪装网盘登录页面...${NC}"
mkdir -p /var/www/x-ui
cat > /var/www/x-ui/index.html << 'HTMLEOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>AList | 登录</title>
<style>
*{margin:0;padding:0;box-sizing:border-box}
body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;background:linear-gradient(135deg,#667eea 0%,#764ba2 100%);min-height:100vh;display:flex;justify-content:center;align-items:center}
.login-card{background:#fff;border-radius:12px;padding:40px;width:380px;box-shadow:0 20px 60px rgba(0,0,0,0.3)}
.logo{text-align:center;font-size:32px;font-weight:700;color:#333;margin-bottom:8px;letter-spacing:2px}
.subtitle{text-align:center;color:#999;font-size:13px;margin-bottom:32px}
.input-group{margin-bottom:20px}
.input-group label{display:block;font-size:13px;color:#555;margin-bottom:6px}
.input-group input{width:100%;height:42px;border:1px solid #e0e0e0;border-radius:6px;padding:0 14px;font-size:14px;transition:border-color .2s;outline:none}
.input-group input:focus{border-color:#667eea}
.btn-login{width:100%;height:44px;background:linear-gradient(135deg,#667eea 0%,#764ba2 100%);border:none;border-radius:6px;color:#fff;font-size:16px;cursor:pointer;margin-top:10px;letter-spacing:2px}
.btn-login:hover{opacity:0.9}
.footer{text-align:center;margin-top:24px;color:#bbb;font-size:12px}
</style>
</head>
<body>
<div class="login-card">
<div class="logo">AList</div>
<div class="subtitle">个人网盘 · 文件管理</div>
<div class="input-group"><label>用户名</label><input type="text" placeholder="请输入用户名"></div>
<div class="input-group"><label>密码</label><input type="password" placeholder="请输入密码"></div>
<button class="btn-login" type="button">登 录</button>
<div class="footer">AList v3 · Powered by Go</div>
</div>
</body>
</html>
HTMLEOF

# 生成自签名占位证书（后续被 acme.sh 正式证书替换）
echo -e "${YELLOW}[*] 生成占位 SSL 证书...${NC}"
mkdir -p /etc/x-ui
openssl req -x509 -nodes -days 1 -newkey rsa:2048 \
  -keyout /etc/x-ui/server.key \
  -out /etc/x-ui/server.crt \
  -subj "/CN=${DOMAIN}"

# 4. 生成 nginx 配置
echo -e "${YELLOW}[4/8] 生成 nginx 配置...${NC}"
ENTRY_COOKIE=$(gen_uuid)
(umask 077; cat > /etc/nginx/conf.d/x-ui.conf << NGINX_EOF
    server {
        listen 443 ssl;

        server_name ${DOMAIN};
        ssl_certificate       /etc/x-ui/server.crt;
        ssl_certificate_key   /etc/x-ui/server.key;

        ssl_session_timeout 1d;
        ssl_session_cache shared:MozSSL:10m;
        ssl_session_tickets off;
        ssl_protocols    TLSv1.2 TLSv1.3;
        ssl_prefer_server_ciphers off;

        # 官方前端使用根路径路由。随机入口仅签发本域会话 Cookie。
        location = /${XUI_PATH} {
            add_header Set-Cookie "xui_entry=${ENTRY_COOKIE}; Path=/; Secure; HttpOnly; SameSite=Lax" always;
            add_header Cache-Control no-store always;
            return 302 /login;
        }
        location = /${XUI_PATH}/ { return 302 /${XUI_PATH}; }

        location / {
            error_page 418 = @panel;
            if (\$cookie_xui_entry = "${ENTRY_COOKIE}") { return 418; }
            root /var/www/x-ui;
            index index.html;
        }

        location = /${SPLIT_PATH} {
            proxy_redirect off;
            proxy_pass http://127.0.0.1:${XRAY_PORT};
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        }

        location @panel {
            proxy_redirect off;
            proxy_pass http://127.0.0.1:${XUI_PORT};
            proxy_http_version 1.1;
            proxy_set_header Host \$host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$remote_addr;
        }
    }

    server {
        listen 80;
        server_name ${DOMAIN};
        location /.well-known/ {
               root /var/www/x-ui;
            }
        location / {
                rewrite ^(.*)\$ https://\$host\$1 permanent;
            }
    }
NGINX_EOF
)
nginx -t
systemctl enable --now cron nginx
systemctl reload nginx

# 5. 安装 acme.sh
echo -e "${YELLOW}[5/8] 安装 acme.sh...${NC}"
curl -fsSL --retry 3 https://get.acme.sh -o "$TMP_XUI/acme.sh"
sh "$TMP_XUI/acme.sh"
ln -s /root/.acme.sh/acme.sh /usr/local/bin/acme.sh
if [ ! -f /root/.acme.sh/acme.sh ]; then
  echo -e "${RED}[错误] acme.sh 安装失败，请检查网络。${NC}"
  exit 1
fi

# 6. 设置默认 CA
echo -e "${YELLOW}[6/8] 设置默认 CA 为 Let's Encrypt...${NC}"
acme.sh --set-default-ca --server letsencrypt

# 7. 签发证书
echo -e "${YELLOW}[7/8] 签发 ECC 证书 (域名: ${DOMAIN})...${NC}"
acme.sh --issue -d "$DOMAIN" -k ec-384 --webroot /var/www/x-ui

# 8. 安装证书并重载 nginx
echo -e "${YELLOW}[8/8] 安装证书到 /etc/x-ui/ 并重载 nginx...${NC}"
acme.sh --install-cert -d "$DOMAIN" --ecc \
    --key-file /etc/x-ui/server.key \
    --fullchain-file /etc/x-ui/server.crt \
    --reloadcmd "nginx -t && systemctl reload nginx"

nginx -t
systemctl restart nginx
systemctl restart x-ui
wait_panel
systemctl restart x-ui-server
fi
VMESS_LINK=$(XUI_USER="$XUI_USER" XUI_PASS="$XUI_PASS" python3 "$TMP_XUI/setup.py" link)
XUI_USER="$XUI_USER" XUI_PASS="$XUI_PASS" python3 "$TMP_XUI/setup.py" final
for service in nginx x-ui x-ui-server cron; do
    systemctl is-active --quiet "$service" || fail "$service 未运行"
    systemctl is-enabled --quiet "$service" || fail "$service 未启用开机启动"
done
# 官方可能只给目录加引号，例如 "/root/.acme.sh"/acme.sh --cron。
has_acme_cron() {
    crontab -l | awk '
        /^[[:space:]]*#/ {next}
        {
            gsub(/["\047]/, "")
            cmd = ($1 ~ /^@/ ? 2 : 6)
            if (($cmd == "/root/.acme.sh/acme.sh" || $cmd == "/usr/local/bin/acme.sh") &&
                $(cmd+1) == "--cron" &&
                ($0 !~ / --home[ \t]/ || $0 ~ / --home[ \t]+\/root\/\.acme\.sh\/?([ \t]|$)/)) found=1
        }
        END {exit !found}'
}
if ! has_acme_cron; then
    echo "[信息] 尝试通过 acme.sh 补装续期任务..."
    LC_ALL=C /root/.acme.sh/acme.sh --install-cronjob --home /root/.acme.sh
    has_acme_cron || fail "未检测到有效的 root 续期任务，请检查 crontab -l"
fi

# 通过本机 Nginx 验证证书、随机入口、Cookie 和真实登录接口。
https_local() {
    curl --noproxy '*' --resolve "$DOMAIN:443:127.0.0.1" -fsS --max-time 15 "$@"
}
https_local -c "$TMP_XUI/cookies" -L "https://$DOMAIN/$XUI_PATH" | grep -i '<script' >/dev/null || fail "面板入口异常"
printf '{"username":"%s","password":"%s"}' "$XUI_USER" "$XUI_PASS" |
    https_local -b "$TMP_XUI/cookies" -H 'Content-Type: application/json' \
        --data-binary @- "https://$DOMAIN/api/login" |
    python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["data"]["token"] else 1)' || fail "HTTPS 面板登录失败"

echo "installed" > /etc/x-ui/.installed

echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}   全部完成！${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo -e "  x-ui 后台:  ${GREEN}https://${DOMAIN}/${XUI_PATH}${NC}"
echo -e "  x-ui 账号:  ${GREEN}${XUI_USER}${NC}"
echo -e "  x-ui 密码:  ${GREEN}${XUI_PASS}${NC}"
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}   VMess 分享链接${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo -e "  ${GREEN}${VMESS_LINK}${NC}"
echo ""
echo -e "${YELLOW}  已启用证书自动续期，无需手动操作。${NC}"
echo ""
