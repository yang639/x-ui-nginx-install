# x-ui + Nginx + SSL 一键安装脚本

自动部署 x-ui 面板并配置 Nginx 反向代理 + Let's Encrypt SSL 证书。



```bash
bash <(curl -Ls https://raw.githubusercontent.com/yang639/x-ui-nginx-install/master/install.sh)
```

或本地运行：

```bash
chmod +x install.sh
./install.sh
```

按提示输入要绑定的域名即可。

## 部署架构

```
用户 → Nginx (443 SSL)
  ├── /                    → 反代 AList 站点
  ├── /{随机 UUID}         → Xray (VMess + WebSocket)
  └── /{随机 UUID}-xui     → x-ui 管理面板
```

- x-ui 默认账号密码为 `admin/admin`，安装后请尽快修改
