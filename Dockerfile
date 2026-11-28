FROM debian:12-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      openvpn tinyproxy iptables curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY tinyproxy.conf /etc/tinyproxy/tinyproxy.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 8888
ENTRYPOINT ["/entrypoint.sh"]
