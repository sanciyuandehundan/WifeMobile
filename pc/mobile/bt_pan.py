"""Windows 蓝牙个人区域网（BT PAN）与 USB 个人热点防偷跑手机流量守护：保留电脑与手机蓝牙直连，阻止系统将默认上网路由切到手机蜂窝热点。"""
from __future__ import annotations

import ctypes
import json
import os
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
POWERSHELL = "powershell.exe"

# 兼容中英文 Windows 蓝牙个人区域网网卡（PnP ID、接口描述与本地化名称）
_ADAPTER_FILTER = (
    "$_.PnPDeviceID -like 'BTH\\MS_BTHPAN*' -or "
    "$_.InterfaceDescription -match 'Apple Mobile Device Ethernet|Personal Area Network|个人区域网|Bluetooth PAN' -or "
    "$_.Name -match '蓝牙网络连接|Bluetooth Network Connection'"
)

_QUERY_SCRIPT = rf"""
$ErrorActionPreference = 'SilentlyContinue'
$adapters = @(Get-NetAdapter | Where-Object {{ {_ADAPTER_FILTER} }})
$rows = @()
foreach ($a in $adapters) {{
    $ifaces = @(Get-NetIPInterface -InterfaceIndex $a.ifIndex)
    foreach ($i in $ifaces) {{
        $rows += [PSCustomObject]@{{
            index = [int]$a.ifIndex
            alias = [string]$a.Name
            family = [string]$i.AddressFamily
            ignore = [string]$i.IgnoreDefaultRoutes
            router_discovery = [string]$i.RouterDiscovery
            metric = [int]$i.InterfaceMetric
            defaults = @(Get-NetRoute -InterfaceIndex $a.ifIndex -AddressFamily $i.AddressFamily | Where-Object {{ $_.DestinationPrefix -in '0.0.0.0/0','::/0' }}).Count
            state = [string]$i.ConnectionState
        }}
    }}
}}
ConvertTo-Json -InputObject $rows -Compress
""".strip()

_APPLY_TEMPLATE = rf"""
$ErrorActionPreference = 'SilentlyContinue'
$mode = '{{mode}}'
$adapters = @(Get-NetAdapter | Where-Object {{{{ {_ADAPTER_FILTER} }}}})
foreach ($a in $adapters) {{{{
    $idx = [int]$a.ifIndex
    if ($mode -eq 'Enabled') {{{{
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -IgnoreDefaultRoutes Enabled -RouterDiscovery Disabled -AutomaticMetric Disabled -InterfaceMetric 9999
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -IgnoreDefaultRoutes Enabled -RouterDiscovery Disabled -AutomaticMetric Disabled -InterfaceMetric 9999
        Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -Confirm:$false
        Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '::/0' -Confirm:$false
    }}}} else {{{{
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -IgnoreDefaultRoutes Disabled -RouterDiscovery ControlledByDHCP -AutomaticMetric Enabled
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -IgnoreDefaultRoutes Disabled -RouterDiscovery Enabled -AutomaticMetric Enabled
        if ($a.Status -eq 'Up') {{{{
            & ipconfig.exe /renew $a.Name | Out-Null
        }}}}
    }}}}
}}}}
""".strip()


@dataclass(frozen=True)
class PanStatus:
    available: bool
    protected: bool
    connected: bool
    count: int = 0
    partial: bool = False


def is_admin() -> bool:
    if os.name != "nt":
        return False
    try:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except (AttributeError, OSError):
        return False


def _run_powershell(script: str, *, timeout: float = 8.0) -> str:
    result = subprocess.run(
        [POWERSHELL, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        timeout=timeout, creationflags=NO_WINDOW,
    )
    if result.returncode != 0:
        raise OSError(result.stderr.strip() or f"PowerShell 退出码 {result.returncode}")
    return result.stdout.strip()


def _row_protected(row: dict) -> bool:
    if str(row.get("ignore", "")).lower() != "enabled":
        return False
    if row.get("metric") != 9999 or row.get("defaults") != 0:
        return False
    return str(row.get("router_discovery", "")).lower() == "disabled"


def parse_status(raw_json: str) -> PanStatus:
    if not raw_json:
        return PanStatus(available=False, protected=False, connected=False, count=0)
    data = json.loads(raw_json)
    rows = [data] if isinstance(data, dict) else list(data) if isinstance(data, list) else []
    if not rows:
        return PanStatus(available=False, protected=False, connected=False, count=0)
    indexes = {row.get("index") for row in rows if row.get("index") is not None}
    protected = all(_row_protected(row) for row in rows)
    connected = any(str(row.get("state", "")).lower() == "connected" for row in rows)
    return PanStatus(available=True, protected=protected, connected=connected, count=len(indexes),
                     partial=not protected and any(str(r.get("ignore")).lower() == "enabled" for r in rows))


def status(*, runner=_run_powershell) -> PanStatus:
    if os.name != "nt" and runner is _run_powershell:
        return PanStatus(available=False, protected=False, connected=False, count=0)
    try:
        return parse_status(runner(_QUERY_SCRIPT))
    except (OSError, ValueError, subprocess.SubprocessError):
        return PanStatus(available=False, protected=False, connected=False, count=0)


def _run_elevated_file(script_path: Path, *, timeout_ms: int = 20000) -> bool:
    """通过 Windows UAC 提权执行 PowerShell 脚本并等待完成。"""
    class SHELLEXECUTEINFOW(ctypes.Structure):
        _fields_ = [
            ("cbSize", ctypes.c_ulong),
            ("fMask", ctypes.c_ulong),
            ("hwnd", ctypes.c_void_p),
            ("lpVerb", ctypes.c_wchar_p),
            ("lpFile", ctypes.c_wchar_p),
            ("lpParameters", ctypes.c_wchar_p),
            ("lpDirectory", ctypes.c_wchar_p),
            ("nShow", ctypes.c_int),
            ("hInstApp", ctypes.c_void_p),
            ("lpIDList", ctypes.c_void_p),
            ("lpClass", ctypes.c_wchar_p),
            ("hkeyClass", ctypes.c_void_p),
            ("dwHotKey", ctypes.c_ulong),
            ("hIconOrMonitor", ctypes.c_void_p),
            ("hProcess", ctypes.c_void_p),
        ]

    SEE_MASK_NOCLOSEPROCESS = 0x00000040
    SW_HIDE = 0
    info = SHELLEXECUTEINFOW()
    info.cbSize = ctypes.sizeof(info)
    info.fMask = SEE_MASK_NOCLOSEPROCESS
    info.lpVerb = "runas"
    info.lpFile = POWERSHELL
    info.lpParameters = f'-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{script_path}"'
    info.nShow = SW_HIDE
    if not ctypes.windll.shell32.ShellExecuteExW(ctypes.byref(info)):
        return False
    handle = info.hProcess
    if not handle:
        return True
    try:
        ctypes.windll.kernel32.WaitForSingleObject(handle, timeout_ms)
        code = ctypes.c_ulong(1)
        ctypes.windll.kernel32.GetExitCodeProcess(handle, ctypes.byref(code))
        return code.value == 0
    finally:
        ctypes.windll.kernel32.CloseHandle(handle)


def set_protected(on: bool, *, runner=_run_powershell, elevated_runner=_run_elevated_file,
                  admin_check=is_admin) -> tuple[bool, PanStatus]:
    """在 Windows 蓝牙个人区域网适配器上开启或关闭防默认路由偷跑流量保护。

    返回 ``(ok, latest_status)``，其中 ``ok`` 表示系统真实状态已与 ``on`` 一致。
    """
    current = status(runner=runner)
    if not current.available:
        return False, current
    if current.protected == on and not current.partial:
        return True, current
    script = _APPLY_TEMPLATE.format(mode="Enabled" if on else "Disabled")
    if admin_check():
        try:
            runner(script)
        except (OSError, subprocess.SubprocessError):
            return False, status(runner=runner)
    else:
        fd, raw_path = tempfile.mkstemp(prefix="wife-bt-pan-", suffix=".ps1")
        path = Path(raw_path)
        try:
            with os.fdopen(fd, "w", encoding="utf-8-sig") as handle:
                handle.write(script)
            if not elevated_runner(path):
                return False, status(runner=runner)
        finally:
            try:
                path.unlink(missing_ok=True)
            except OSError:
                pass
    updated = status(runner=runner)
    return updated.available and updated.protected == on and not updated.partial, updated


def sync_preference(wanted: bool | None, *, runner=_run_powershell, admin_check=is_admin) -> PanStatus:
    """后台静默巡检：当用户已保存开关偏好且当前具备管理员权限时，自动修复被驱动重置的路由保护，不重复弹 UAC。"""
    current = status(runner=runner)
    if wanted is None or not current.available or (current.protected == wanted and not current.partial) or not admin_check():
        return current
    _, updated = set_protected(wanted, runner=runner, admin_check=admin_check)
    return updated
