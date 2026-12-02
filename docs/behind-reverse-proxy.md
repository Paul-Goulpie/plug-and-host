# Running behind an existing front web server

Use this mode when the local network already has a web server that owns
ports 80/443 on the router (for example Apache on `192.168.1.10`), and the
Pi must not take them over.

```
Internet ──► router ──► front Apache 192.168.1.10 :443   (unchanged)
                           │  hosted domains only
                           └──► Orange Pi :443 (Caddy) ──► site containers
```

## Pi configuration (`.env`)

```sh
DEPLOY_MODE=behind-proxy
FRONTEND_PROXY_IPS=192.168.1.10/32
```

In this mode the appliance:

- does **not** request UPnP port mappings (the front server keeps 80/443);
- does **not** update DNS records: they already point to the router's
  public IP. Publishing an AAAA for the Pi would let IPv6 clients bypass
  the front server, so no AAAA is published either;
- accepts 80/443 **only** from `FRONTEND_PROXY_IPS` (nftables, see
  `docs/firewall.md`), and SSH only from private addresses (LAN, VPN);
- still obtains its own certificates through the DNS-01 challenge, so the
  front-to-Pi hop stays encrypted and verifiable;
- trusts `X-Forwarded-For` from the front server only, so the sites see
  the real client IP.

## Front server configuration (Apache example)

The front server terminates TLS for the hosted domains (with the
certificates it already manages) and forwards them to the Pi over HTTPS.
Nothing else on the front server changes. Modules: `ssl`, `proxy`,
`proxy_http`, `headers`.

```apache
<VirtualHost *:443>
    ServerName agora1.example.org

    SSLEngine on
    SSLCertificateFile    /etc/letsencrypt/live/agora1.example.org/fullchain.pem
    SSLCertificateKeyFile /etc/letsencrypt/live/agora1.example.org/privkey.pem

    # Forward to the Pi over TLS, keeping the original Host header so that
    # SNI and certificate checks use the real domain name.
    SSLProxyEngine        on
    SSLProxyVerify        require
    SSLProxyCheckPeerName on
    SSLProxyCACertificateFile /etc/ssl/certs/ca-certificates.crt
    ProxyPreserveHost     on
    RequestHeader set X-Forwarded-Proto "https"

    ProxyPass        / https://ORANGE_PI_LAN_IP/
    ProxyPassReverse / https://ORANGE_PI_LAN_IP/
</VirtualHost>

<VirtualHost *:80>
    ServerName agora1.example.org
    Redirect permanent / https://agora1.example.org/
</VirtualHost>
```

Repeat for each hosted domain. Give the Pi a fixed LAN address (a DHCP
reservation on the router).

> To verify on the real setup: with `ProxyPreserveHost on`, Apache 2.4
> should send the preserved Host as SNI and check the backend certificate
> against it. If not, fall back to `SSLProxyCheckPeerName off`, keeping
> `SSLProxyVerify require`.

## Switching to standalone

When the Pi moves to its final location, set `DEPLOY_MODE=standalone` and
`FRONTEND_PROXY_IPS=127.0.0.1/32`. UPnP, DDNS and the open firewall rules
then take over automatically.
