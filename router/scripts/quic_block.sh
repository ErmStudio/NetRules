#!/bin/sh
# Блокируем QUIC (UDP 443), чтобы HTTP/3 не обходил правила.
# Редирект в mihomo работает только по TCP, поэтому любой QUIC-запрос уходит
# напрямую с российского IP. Для Google это ломало регион Gemini, для
# Cloudflare — вход в OpenAI («unsupported_country_region_territory» на
# auth.openai.com: браузер шёл туда по HTTP/3, мимо прокси).
# Отказ отдаём ICMP, браузеры это понимают и переходят на TCP.
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin

# Google
for net in 142.250.0.0/15 172.217.0.0/16 216.58.192.0/19 64.233.160.0/19 74.125.0.0/16 \
           108.177.0.0/17 209.85.128.0/17 142.251.0.0/16 172.253.0.0/16 142.252.0.0/14 173.194.0.0/16; do
  iptables -C FORWARD -p udp --dport 443 -d "$net" -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || \
    iptables -I FORWARD 1 -p udp --dport 443 -d "$net" -j REJECT --reject-with icmp-port-unreachable 2>/dev/null
done

# Cloudflare (openai/chatgpt, cloudflare-dns и половина интернета за ним)
for net in 173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 \
           108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 \
           162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22; do
  iptables -C FORWARD -p udp --dport 443 -d "$net" -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || \
    iptables -I FORWARD 1 -p udp --dport 443 -d "$net" -j REJECT --reject-with icmp-port-unreachable 2>/dev/null
done
