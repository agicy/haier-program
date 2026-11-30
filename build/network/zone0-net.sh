#!/bin/sh
# zone0: bridge, two taps, management IP 192.168.255.2/24
set -eu
ip tuntap add dev tap0 mode tap 2>/dev/null || true
ip tuntap add dev tap1 mode tap 2>/dev/null || true
ip link set tap0 up
ip link set tap1 up
ip link add br0 type bridge 2>/dev/null || true
ip link set eth0 master br0 2>/dev/null || true
ip link set tap0 master br0 2>/dev/null || true
ip link set tap1 master br0 2>/dev/null || true
ip addr replace 192.168.255.2/24 dev br0
ip link set br0 up
