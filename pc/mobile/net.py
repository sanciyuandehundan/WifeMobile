"""本机网卡地址读取（不询问任何外部服务；蓝牙热点网卡仅保留点对点局域网地址，不将其蜂窝 IPv6 暴露为电脑公网地址）。"""
from __future__ import annotations

import ipaddress
import socket

import psutil

VIRTUAL = ipaddress.ip_network("198.18.0.0/15")       # 代理虚拟网卡（Mihomo、Clash TUN）网段
BT_PAN_IPV4 = ipaddress.ip_network("172.20.10.0/28")  # iPhone 个人热点（蓝牙 PAN / USB）点对点内网段
GLOBAL6 = ipaddress.ip_network("2000::/3")
PORT = 18766
_BT_HINTS = ("apple mobile device ethernet", "bluetooth", "bthpan", "personal area", "蓝牙", "个人区域网")


def addr(host: str, port: int) -> str:
    return f"[{host}]:{port}" if ":" in host else f"{host}:{port}"


def _interfaces() -> dict[str, list[ipaddress._BaseAddress]]:
    stats = psutil.net_if_stats()
    by_nic: dict[str, list[ipaddress._BaseAddress]] = {}
    for name, entries in psutil.net_if_addrs().items():
        if not getattr(stats.get(name), "isup", False):
            continue
        ips = []
        for entry in entries:
            if entry.family in (socket.AF_INET, socket.AF_INET6):
                try:
                    ips.append(ipaddress.ip_address(entry.address.split("%")[0]))
                except ValueError:
                    continue
        if ips:
            by_nic[name] = ips
    return by_nic


def _is_bt_pan_nic(name: str, ips: list[ipaddress._BaseAddress]) -> bool:
    low = name.lower()
    if any(hint in low for hint in _BT_HINTS):
        return True
    return any(ip.version == 4 and ip in BT_PAN_IPV4 for ip in ips)


def lan_ipv4() -> list[str]:
    found = set()
    for ips in _interfaces().values():
        for ip in ips:
            if ip.version == 4 and ip.is_private and not ip.is_loopback and not ip.is_link_local and ip not in VIRTUAL:
                found.add(str(ip))
    return sorted(found)


def global_ipv6(*, exclude_bt_pan: bool = True) -> list[str]:
    """返回电脑自身的公网 IPv6 地址；默认剔除蓝牙热点网卡从手机蜂窝网络分到的 IPv6，防止电脑经手机流量跑 DHT 或外网中转。"""
    found = set()
    for name, ips in _interfaces().items():
        if exclude_bt_pan and _is_bt_pan_nic(name, ips):
            continue
        for ip in ips:
            if ip.version == 6 and ip in GLOBAL6:
                found.add(str(ip))
    return sorted(found)
