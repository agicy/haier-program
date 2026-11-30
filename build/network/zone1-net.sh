#!/bin/sh
# zone1: AI/Web, 192.168.255.3/24, gateway zone0 .2
set -eu
ip addr replace 192.168.255.3/24 dev eth0
ip link set eth0 up
ip route replace default via 192.168.255.2
