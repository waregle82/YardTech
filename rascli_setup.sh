#!/usr/bin/env bash
# =============================================================================
# YARDTECH RASCLI SETUP (Raspberry Pi Tools Installer)
# Standalone GUI + CLI tool installer (not run under install_python.py)
# =============================================================================
set -uo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
LOG_DIR="${HOME:-/root}/.pi_tool_logs"
mkdir -p "$LOG_DIR" 2>/dev/null || true

# Rotate logs keeping up to 5 most recent runs
mapfile -t _OLD_LOGS < <(ls -1t "${LOG_DIR}/"*_pi_tool_install.log 2>/dev/null || true)
if (( ${#_OLD_LOGS[@]} >= 5 )); then
  for _old in "${_OLD_LOGS[@]:4}"; do
    rm -f "$_old" 2>/dev/null || true
  done
fi

RUN_TS="$(date +%Y%m%d-%H%M%S)"
LOGFILE="${LOG_DIR}/${RUN_TS}_pi_tool_install.log"
FALLBACK_LOG="/var/log/pi-tool-install.log"
if ! touch "$LOGFILE" 2>/dev/null; then
  LOGFILE="$FALLBACK_LOG"
fi
exec > >(tee -a "$LOGFILE") 2>&1

# Defaults & CLI flags
INCLUDE_PENTEST=0
DRY_RUN=0
CLI_MODE=0
SKIP_PREFLIGHT=0
NEW_HOSTNAME=""
EXTRA_APT_RAW=""
EXTRA_PIP_RAW=""
STATIC_NET_RAW=""
WIFI_CREDS_RAW=""

SUDO_KEEPALIVE_PID=""
ASKPASS_FILE=""

cleanup() {
  local exit_code=$?
  if [ -n "$SUDO_KEEPALIVE_PID" ]; then
    kill "$SUDO_KEEPALIVE_PID" >/dev/null 2>&1 || true
    wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    SUDO_KEEPALIVE_PID=""
  fi
  if [ -n "$ASKPASS_FILE" ] && [ -f "$ASKPASS_FILE" ]; then
    rm -f "$ASKPASS_FILE" >/dev/null 2>&1 || true
    ASKPASS_FILE=""
  fi
  if [ "${EUID:-1}" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    sudo -k >/dev/null 2>&1 || true
  fi
  return "$exit_code"
}
trap cleanup EXIT INT TERM

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Standalone installer for Raspberry Pi networking, diagnostic, and optional
penetration-testing tools (APT + pip), with a native GTK3 GUI & live runner.

Options:
  --gui                 Launch GTK3 interactive GUI (default when DISPLAY is set)
  --cli                 Run in terminal/CLI mode without GTK dialogs
  --pen-test            Include penetration-testing APT packages (hydra, nikto, beef, yersinia)
  --dry-run             Simulate actions without modifying packages or system settings
  --no-preflight        Skip network connectivity and apt-cache availability checks
  --hostname NAME       Set system hostname (format: rasli##, e.g. rasli01)
  --extra-apt LIST      Comma/space-separated extra APT packages to install
  --extra-pip LIST      Comma/space-separated extra Python packages to install via pip
  --static-net SPEC     Static network specs separated by ';':
                        iface=ip[/prefix],gateway,dns1[;dns2...]
                        Example: eth0=192.168.1.50/24,192.168.1.1,1.1.1.1
  --wifi-creds SPEC     Wi-Fi credentials separated by ';':
                        iface:ssid:password
                        Example: wlan0:MyHomeSSID:SecretPass123
  --help, -h            Show this help message and exit

Exit codes:
  0   Success (or dry-run / all selected items succeeded)
  1   One or more installation errors occurred
  2   Network or preflight check failed
  99  User cancelled or skipped selection
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --pen-test) INCLUDE_PENTEST=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --cli) CLI_MODE=1; shift ;;
    --gui) CLI_MODE=0; shift ;;
    --no-preflight) SKIP_PREFLIGHT=1; shift ;;
    --hostname)
      if [ "$#" -lt 2 ]; then
        echo "Error: --hostname requires an argument." >&2
        exit 1
      fi
      NEW_HOSTNAME="$2"
      shift 2
      ;;
    --hostname=*)
      NEW_HOSTNAME="${1#--hostname=}"
      shift
      ;;
    --extra-apt)
      if [ "$#" -lt 2 ]; then
        echo "Error: --extra-apt requires an argument." >&2
        exit 1
      fi
      EXTRA_APT_RAW="$2"
      shift 2
      ;;
    --extra-apt=*)
      EXTRA_APT_RAW="${1#--extra-apt=}"
      shift
      ;;
    --extra-pip)
      if [ "$#" -lt 2 ]; then
        echo "Error: --extra-pip requires an argument." >&2
        exit 1
      fi
      EXTRA_PIP_RAW="$2"
      shift 2
      ;;
    --extra-pip=*)
      EXTRA_PIP_RAW="${1#--extra-pip=}"
      shift
      ;;
    --static-net)
      if [ "$#" -lt 2 ]; then
        echo "Error: --static-net requires an argument." >&2
        exit 1
      fi
      STATIC_NET_RAW="$2"
      shift 2
      ;;
    --static-net=*)
      STATIC_NET_RAW="${1#--static-net=}"
      shift
      ;;
    --wifi-creds)
      if [ "$#" -lt 2 ]; then
        echo "Error: --wifi-creds requires an argument." >&2
        exit 1
      fi
      WIFI_CREDS_RAW="$2"
      shift 2
      ;;
    --wifi-creds=*)
      WIFI_CREDS_RAW="${1#--wifi-creds=}"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

can_use_gtk() {
  [ "$CLI_MODE" -eq 0 ] && [ -n "${DISPLAY:-}" ] && \
    python3 -c "import gi; gi.require_version('Gtk', '3.0'); from gi.repository import Gtk" >/dev/null 2>&1
}

# =============================================================================
# SUDO AUTHENTICATION & KEEP-ALIVE LIFECYCLE
# =============================================================================
prompt_sudo_password_gui() {
  python3 - <<'PY'
import sys
import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, GLib

error_msg = ""
while True:
    dlg = Gtk.Dialog(
        title="Authentication Required — YardTech Rascli",
        modal=True,
        destroy_with_parent=True,
    )
    dlg.set_default_size(430, -1)
    dlg.set_position(Gtk.WindowPosition.CENTER)
    dlg.add_button("Cancel", Gtk.ResponseType.CANCEL)
    ok_btn = dlg.add_button("Authenticate", Gtk.ResponseType.OK)
    ok_btn.get_style_context().add_class("suggested-action")
    dlg.set_default_response(Gtk.ResponseType.OK)

    box = dlg.get_content_area()
    box.set_spacing(10)
    box.set_margin_top(14)
    box.set_margin_bottom(14)
    box.set_margin_start(16)
    box.set_margin_end(16)

    lbl = Gtk.Label()
    lbl.set_xalign(0)
    lbl.set_line_wrap(True)
    markup = (
        "<b>Administrator Privileges Required</b>\n"
        "<span size='small'>Enter your sudo password once. Credentials stay active while this tool runs.</span>"
    )
    if error_msg:
        markup += f"\n<span foreground='#c01c28'><b>{GLib.markup_escape_text(error_msg)}</b></span>"
    lbl.set_markup(markup)
    box.pack_start(lbl, False, False, 0)

    entry = Gtk.Entry()
    entry.set_visibility(False)
    entry.set_invisible_char("•")
    entry.set_placeholder_text("Password")
    entry.set_activates_default(True)
    entry.set_margin_top(4)
    box.pack_start(entry, False, False, 0)

    dlg.show_all()
    entry.grab_focus()
    resp = dlg.run()
    pw = entry.get_text()
    dlg.destroy()

    if resp != Gtk.ResponseType.OK:
        sys.exit(99)

    if not pw:
        error_msg = "Password cannot be empty."
        continue

    sys.stdout.write(pw)
    sys.stdout.flush()
    pw = ""
    sys.exit(0)
PY
}

setup_askpass_helper() {
  if [ -z "$ASKPASS_FILE" ]; then
    ASKPASS_FILE="$(mktemp /tmp/yardtech-askpass-XXXXXX.sh)"
    cat <<'EOF' > "$ASKPASS_FILE"
#!/usr/bin/env bash
python3 - <<'PY'
import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk

dlg = Gtk.Dialog(title="sudo Password Prompt", modal=True, destroy_with_parent=True)
dlg.set_default_size(380, -1)
dlg.set_position(Gtk.WindowPosition.CENTER)
dlg.add_button("Cancel", Gtk.ResponseType.CANCEL)
ok = dlg.add_button("OK", Gtk.ResponseType.OK)
ok.get_style_context().add_class("suggested-action")
dlg.set_default_response(Gtk.ResponseType.OK)

box = dlg.get_content_area()
box.set_spacing(8)
box.set_margin_top(12)
box.set_margin_bottom(12)
box.set_margin_start(14)
box.set_margin_end(14)

lbl = Gtk.Label(label="Enter password for sudo:")
lbl.set_xalign(0)
box.pack_start(lbl, False, False, 0)

entry = Gtk.Entry()
entry.set_visibility(False)
entry.set_invisible_char("•")
entry.set_activates_default(True)
box.pack_start(entry, False, False, 0)

dlg.show_all()
entry.grab_focus()
resp = dlg.run()
text = entry.get_text()
dlg.destroy()

if resp == Gtk.ResponseType.OK:
    print(text)
    raise SystemExit(0)
raise SystemExit(1)
PY
EOF
    chmod 700 "$ASKPASS_FILE"
  fi
  export SUDO_ASKPASS="$ASKPASS_FILE"
}

start_sudo_keepalive() {
  if [ "$EUID" -eq 0 ]; then
    return 0
  fi
  if [ -n "$SUDO_KEEPALIVE_PID" ]; then
    return 0
  fi
  (
    while true; do
      sleep 45
      sudo -n -v >/dev/null 2>&1 || true
    done
  ) &
  SUDO_KEEPALIVE_PID=$!
}

ensure_privileges() {
  if [ "$EUID" -eq 0 ]; then
    SUDO_CMD=""
    return 0
  fi

  if ! command -v sudo >/dev/null 2>&1; then
    echo "❌ sudo is not installed and script is not running as root." >&2
    return 1
  fi

  SUDO_CMD="sudo"

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[DRY RUN] Skipping sudo credential prompt and keep-alive."
    return 0
  fi

  if sudo -n -v >/dev/null 2>&1; then
    echo "✅ Existing sudo session active."
    start_sudo_keepalive
    return 0
  fi

  if can_use_gtk; then
    local attempt=0
    while (( attempt < 3 )); do
      ((attempt++))
      local pw_rc=0
      local pw_val=""
      pw_val="$(prompt_sudo_password_gui)" || pw_rc=$?
      if [ "$pw_rc" -eq 99 ]; then
        echo "User cancelled sudo authentication."
        return 99
      fi
      if printf '%s\n' "$pw_val" | sudo -S -v >/dev/null 2>&1; then
        pw_val=""
        unset pw_val
        echo "✅ Authenticated sudo session via GUI."
        start_sudo_keepalive
        return 0
      fi
      pw_val=""
      unset pw_val
      echo "⚠️  Incorrect sudo password (attempt $attempt of 3)."
    done
    echo "❌ Failed to authenticate with sudo after 3 attempts." >&2
    return 1
  else
    setup_askpass_helper
    if sudo -v; then
      echo "✅ Authenticated sudo session."
      start_sudo_keepalive
      return 0
    fi
    echo "❌ Failed to authenticate with sudo." >&2
    return 1
  fi
}

run_priv() {
  if [ -n "$SUDO_CMD" ]; then
    "$SUDO_CMD" "$@"
  else
    "$@"
  fi
}

# =============================================================================
# PACKAGE DEFINITIONS
# =============================================================================
APT_CORE_PACKAGES=(
  dirb
  geany
  iperf3
  iptables
  netcat-traditional
  netsniff-ng
  nmap
  ostinato
  rpi-connect
  tcpdump
  telnet
  traceroute
  wireshark
  xrdp
)

PENTEST_PACKAGES=(beef hydra nikto yersinia)
PIP_PACKAGES=(scapy)

# =============================================================================
# FULL GTK3 INTERACTIVE WORKBENCH (CONFIG + LIVE CONSOLE + SUMMARY)
# =============================================================================
run_full_gtk_workbench() {
  local cur_host
  cur_host="$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo "raspberrypi")"

  python3 - "$cur_host" "$NEW_HOSTNAME" "$INCLUDE_PENTEST" "$DRY_RUN" "$EXTRA_APT_RAW" "$EXTRA_PIP_RAW" "$SKIP_PREFLIGHT" "$LOGFILE" "$STATIC_NET_RAW" "$WIFI_CREDS_RAW" <<'PY'
import ipaddress
import os
import re
import shutil
import sys
import shlex
import subprocess
import threading
import time
import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, Gdk, GLib, Pango

(
    cur_hostname,
    init_hostname,
    init_pentest,
    init_dry_run,
    init_extra_apt,
    init_extra_pip,
    skip_preflight_flag,
    logfile_path,
    init_static_net,
    init_wifi_creds,
) = sys.argv[1:11]

init_pentest_b = init_pentest == "1"
init_dry_b = init_dry_run == "1"
skip_preflight_b = skip_preflight_flag == "1"
euid = os.geteuid()

descriptions = {
    "xrdp": "Remote Desktop Protocol (RDP) server",
    "wireshark": "Network protocol analyzer",
    "nmap": "Network discovery and security auditing scanner",
    "tcpdump": "Command-line packet analyzer",
    "traceroute": "Network route tracing diagnostic tool",
    "netsniff-ng": "High-performance network analyzer and toolkit",
    "iptables": "Packet filter and firewall administration tool",
    "ostinato": "Network traffic generator and analyzer",
    "iperf3": "TCP/UDP network bandwidth measurement tool",
    "telnet": "Telnet client for interactive remote connections",
    "netcat-traditional": "Networking utility for reading/writing TCP/UDP connections",
    "dirb": "Web content scanner",
    "rpi-connect": "Raspberry Pi remote access and screen sharing client",
    "geany": "Lightweight GTK text editor and IDE",
    "hydra": "Parallelized network login cracker (pen-test)",
    "nikto": "Web server vulnerability scanner (pen-test)",
    "beef": "Browser Exploitation Framework (pen-test)",
    "yersinia": "Layer-2 network protocol assessment tool (pen-test)",
    "scapy": "Interactive packet manipulation library (pip)",
}

core_pkgs = sorted([
    "xrdp", "wireshark", "nmap", "tcpdump", "traceroute", "netsniff-ng",
    "iptables", "ostinato", "iperf3", "telnet", "netcat-traditional",
    "dirb", "rpi-connect", "geany",
])
pentest_pkgs = sorted(["hydra", "nikto", "beef", "yersinia"])
pip_pkgs = sorted(["scapy"])

HOSTNAME_RE = re.compile(r"^rascli\d{2}$")

def parse_pkg_tokens(raw_text):
    tokens = re.split(r"[\s,]+", raw_text.strip())
    out = []
    seen = set()
    for t in tokens:
        t = t.strip()
        if not t:
            continue
        if t not in seen:
            seen.add(t)
            out.append(t)
    return out

def discover_network_devices():
    """Return list of dicts: {'iface': str, 'is_wifi': bool, 'state': str, 'ipv4': str}."""
    devices = []
    net_sys = "/sys/class/net"
    ifaces = []
    if os.path.isdir(net_sys):
        ifaces = sorted(d for d in os.listdir(net_sys) if d != "lo")
    if not ifaces:
        try:
            res = subprocess.run(["ip", "-o", "link", "show"], capture_output=True, text=True, check=False)
            for line in res.stdout.splitlines():
                parts = line.split(":", 2)
                if len(parts) >= 2:
                    name = parts[1].strip().split("@")[0]
                    if name and name != "lo" and name not in ifaces:
                        ifaces.append(name)
        except Exception:
            pass

    for name in ifaces:
        is_wifi = os.path.isdir(os.path.join(net_sys, name, "wireless")) or os.path.isdir(os.path.join(net_sys, name, "phy80211"))
        if not is_wifi and shutil.which("iw"):
            chk = subprocess.run(["iw", "dev", name, "info"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
            if chk.returncode == 0:
                is_wifi = True

        state = "DOWN"
        state_file = os.path.join(net_sys, name, "operstate")
        if os.path.isfile(state_file):
            try:
                state = open(state_file, "r", encoding="utf-8").read().strip().upper()
            except Exception:
                pass

        ipv4 = ""
        try:
            addr_res = subprocess.run(["ip", "-4", "-o", "addr", "show", "dev", name], capture_output=True, text=True, check=False)
            for aline in addr_res.stdout.splitlines():
                m = re.search(r"\binet\s+(\S+)", aline)
                if m:
                    ipv4 = m.group(1)
                    break
        except Exception:
            pass

        devices.append({
            "iface": name,
            "is_wifi": is_wifi,
            "state": state,
            "ipv4": ipv4,
        })

    if not devices:
        devices.append({"iface": "eth0", "is_wifi": False, "state": "UNKNOWN", "ipv4": ""})
        devices.append({"iface": "wlan0", "is_wifi": True, "state": "UNKNOWN", "ipv4": ""})
    return devices

def parse_initial_static_net(raw_str):
    # Format: iface=ip[/prefix],gateway,dns1[;dns2...]
    parsed = {}
    if not raw_str.strip():
        return parsed
    for item in raw_str.split(";"):
        item = item.strip()
        if not item or "=" not in item:
            continue
        iface, rest = item.split("=", 1)
        iface = iface.strip()
        parts = [p.strip() for p in rest.split(",")]
        ip_cidr = parts[0] if len(parts) > 0 else ""
        gw = parts[1] if len(parts) > 1 else ""
        dns = " ".join(parts[2:]) if len(parts) > 2 else ""
        parsed[iface] = {"enabled": True, "ip": ip_cidr, "gw": gw, "dns": dns}
    return parsed

def parse_initial_wifi_creds(raw_str):
    # Format: iface:ssid:password separated by ';'
    parsed = {}
    if not raw_str.strip():
        return parsed
    for item in raw_str.split(";"):
        item = item.strip()
        if not item:
            continue
        parts = item.split(":", 2)
        if len(parts) >= 2:
            iface = parts[0].strip()
            ssid = parts[1].strip()
            psk = parts[2] if len(parts) > 2 else ""
            parsed[iface] = {"enabled": bool(ssid), "ssid": ssid, "psk": psk}
    return parsed

def validate_ip_cidr(val):
    s = val.strip()
    if "/" in s:
        iface_net = ipaddress.ip_interface(s)
        if iface_net.version != 4:
            raise ValueError("Only IPv4 is supported")
        return str(iface_net.with_prefixlen)
    addr = ipaddress.IPv4Address(s)
    return f"{addr}/24"

def validate_ipv4_addr(val):
    s = val.strip()
    if not s:
        return ""
    return str(ipaddress.IPv4Address(s))

def validate_dns_list(val):
    tokens = [t.strip() for t in re.split(r"[\s,;]+", val.strip()) if t.strip()]
    validated = []
    for t in tokens:
        validated.append(str(ipaddress.IPv4Address(t)))
    return validated

class RascliWorkbenchWindow(Gtk.Window):
    def __init__(self):
        super().__init__(title="YardTech Rascli — Raspberry Pi Setup Workbench")
        self.set_border_width(14)
        self.set_position(Gtk.WindowPosition.CENTER)

        w, h = 920, 740
        disp = Gdk.Display.get_default()
        if disp is not None:
            mon = disp.get_primary_monitor() or disp.get_monitor(0)
            if mon is not None:
                wa = mon.get_workarea()
                w = min(w, int(wa.width * 0.94))
                h = min(h, int(wa.height * 0.90))
        self.set_default_size(w, h)

        self.exit_code_result = 0
        self.worker_thread = None
        self.keepalive_stop = threading.Event()
        self.keepalive_thread = None
        self.sudo_ready = (euid == 0)

        self.net_devices = discover_network_devices()
        self.static_widgets = {}
        self.wifi_widgets = {}
        self.net_tab_opened = bool(init_static_net.strip() or init_wifi_creds.strip())
        self.net_tab_page_num = 1

        self.stack = Gtk.Stack()
        self.stack.set_transition_type(Gtk.StackTransitionType.SLIDE_LEFT_RIGHT)
        self.stack.set_transition_duration(200)
        self.add(self.stack)

        self._build_config_page()
        self._build_exec_page()
        self._build_summary_page()

        self.stack.set_visible_child_name("config")
        self.connect("delete-event", self._on_window_delete)

    def _on_window_delete(self, _win, _event):
        if self.worker_thread and self.worker_thread.is_alive():
            dlg = Gtk.MessageDialog(
                transient_for=self,
                modal=True,
                message_type=Gtk.MessageType.WARNING,
                buttons=Gtk.ButtonsType.YES_NO,
                text="Setup is currently running",
            )
            dlg.format_secondary_text("Closing now will stop monitoring the active step. Exit anyway?")
            resp = dlg.run()
            dlg.destroy()
            if resp != Gtk.ResponseType.YES:
                return True
        self._stop_sudo_session()
        self.exit_code_result = 99 if self.stack.get_visible_child_name() == "config" else self.exit_code_result
        Gtk.main_quit()
        return False

    def _start_sudo_keepalive(self):
        if euid == 0:
            self.sudo_ready = True
            return
        self.keepalive_stop.clear()
        if self.keepalive_thread and self.keepalive_thread.is_alive():
            return
        def loop():
            while not self.keepalive_stop.wait(45):
                subprocess.run(["sudo", "-n", "-v"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        self.keepalive_thread = threading.Thread(target=loop, daemon=True)
        self.keepalive_thread.start()

    def _stop_sudo_session(self):
        self.keepalive_stop.set()
        if euid != 0:
            subprocess.run(["sudo", "-k"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)

    def _authenticate_sudo_gui(self, dry_run):
        if euid == 0:
            self.sudo_ready = True
            return True
        if dry_run:
            return True
        chk = subprocess.run(["sudo", "-n", "-v"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        if chk.returncode == 0:
            self.sudo_ready = True
            self._start_sudo_keepalive()
            return True

        err_text = ""
        for _ in range(3):
            dlg = Gtk.Dialog(
                title="sudo Authentication",
                transient_for=self,
                modal=True,
                destroy_with_parent=True,
            )
            dlg.set_default_size(430, -1)
            dlg.set_position(Gtk.WindowPosition.CENTER)
            dlg.add_button("Cancel", Gtk.ResponseType.CANCEL)
            auth_btn = dlg.add_button("Authenticate", Gtk.ResponseType.OK)
            auth_btn.get_style_context().add_class("suggested-action")
            dlg.set_default_response(Gtk.ResponseType.OK)

            box = dlg.get_content_area()
            box.set_spacing(10)
            box.set_margin_top(14)
            box.set_margin_bottom(14)
            box.set_margin_start(16)
            box.set_margin_end(16)

            lbl = Gtk.Label()
            lbl.set_xalign(0)
            lbl.set_line_wrap(True)
            markup = (
                "<b>Enter sudo Password</b>\n"
                "<span size='small'>Credentials will be cached for this session while the installer runs.</span>"
            )
            if err_text:
                markup += f"\n<span foreground='#c01c28'><b>{GLib.markup_escape_text(err_text)}</b></span>"
            lbl.set_markup(markup)
            box.pack_start(lbl, False, False, 0)

            pw_entry = Gtk.Entry()
            pw_entry.set_visibility(False)
            pw_entry.set_invisible_char("•")
            pw_entry.set_placeholder_text("Password")
            pw_entry.set_activates_default(True)
            box.pack_start(pw_entry, False, False, 0)

            dlg.show_all()
            pw_entry.grab_focus()
            resp = dlg.run()
            pw = pw_entry.get_text()
            dlg.destroy()

            if resp != Gtk.ResponseType.OK:
                return False
            if not pw:
                err_text = "Password is required."
                continue

            res = subprocess.run(
                ["sudo", "-S", "-v"],
                input=pw + "\n",
                text=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            pw = ""
            del pw
            if res.returncode == 0:
                self.sudo_ready = True
                self._start_sudo_keepalive()
                return True
            err_text = "Authentication failed. Try again."

        return False

    def _build_config_page(self):
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)

        title = Gtk.Label()
        title.set_xalign(0)
        title.set_markup(
            "<span size='large'><b>YardTech Rascli — Raspberry Pi Setup</b></span>\n"
            "<span size='small'>Configure hostname, network interfaces (static IP/gateway/DNS &amp; Wi-Fi), and Pi tools.</span>"
        )
        page.pack_start(title, False, False, 0)

        cfg_frame = Gtk.Frame(label="System Hostname & Additional Packages")
        cfg_grid = Gtk.Grid(column_spacing=10, row_spacing=8)
        cfg_grid.set_border_width(10)

        self.hostname_chk = Gtk.CheckButton(label="Set Hostname:")
        self.hostname_chk.set_active(bool(init_hostname))

        self.hostname_entry = Gtk.Entry()
        self.hostname_entry.set_text(init_hostname if init_hostname else cur_hostname)
        self.hostname_entry.set_placeholder_text("e.g. rasli01")
        self.hostname_entry.set_sensitive(self.hostname_chk.get_active())
        self.hostname_entry.set_hexpand(True)

        cur_host_lbl = Gtk.Label(label=f"Current: {cur_hostname}")
        cur_host_lbl.set_xalign(1)

        self.hostname_chk.connect("toggled", lambda b: self.hostname_entry.set_sensitive(b.get_active()))

        cfg_grid.attach(self.hostname_chk, 0, 0, 1, 1)
        cfg_grid.attach(self.hostname_entry, 1, 0, 1, 1)
        cfg_grid.attach(cur_host_lbl, 2, 0, 1, 1)

        extra_apt_lbl = Gtk.Label(label="Extra APT Packages:", xalign=0)
        self.extra_apt_entry = Gtk.Entry()
        self.extra_apt_entry.set_text(init_extra_apt)
        self.extra_apt_entry.set_placeholder_text("Optional extra apt packages (space or comma separated, e.g. htop, jq)")
        self.extra_apt_entry.set_hexpand(True)

        extra_pip_lbl = Gtk.Label(label="Extra pip3 Packages:", xalign=0)
        self.extra_pip_entry = Gtk.Entry()
        self.extra_pip_entry.set_text(init_extra_pip)
        self.extra_pip_entry.set_placeholder_text("Optional extra Python packages via pip3 (space or comma separated, e.g. rich, paramiko)")
        self.extra_pip_entry.set_hexpand(True)

        cfg_grid.attach(extra_apt_lbl, 0, 1, 1, 1)
        cfg_grid.attach(self.extra_apt_entry, 1, 1, 2, 1)
        cfg_grid.attach(extra_pip_lbl, 0, 2, 1, 1)
        cfg_grid.attach(self.extra_pip_entry, 1, 2, 2, 1)

        cfg_frame.add(cfg_grid)
        page.pack_start(cfg_frame, False, False, 0)

        # Prominent CSS styling for notebook tabs so users easily spot Packages vs Network & Wi-Fi
        css_provider = Gtk.CssProvider()
        css_provider.load_from_data(b"""
        notebook > header > tabs > tab {
            padding: 10px 18px;
            font-weight: 700;
            font-size: 14pt;
            border-bottom: 3px solid transparent;
            border-radius: 6px 6px 0 0;
        }
        notebook > header > tabs > tab.pkg-tab,
        notebook > header > tabs > tab.pkg-tab > label {
            color: #1b6e2e;
            background-color: rgba(46, 160, 67, 0.16);
            border-bottom-color: rgba(46, 160, 67, 0.50);
        }
        notebook > header > tabs > tab.pkg-tab:checked,
        notebook > header > tabs > tab.pkg-tab:checked > label {
            color: #0f4c1e;
            background-color: rgba(46, 160, 67, 0.40);
            border-bottom: 3px solid #26a269;
        }
        notebook > header > tabs > tab.net-tab,
        notebook > header > tabs > tab.net-tab > label {
            color: #134e9c;
            background-color: rgba(28, 113, 216, 0.16);
            border-bottom-color: rgba(28, 113, 216, 0.50);
        }
        notebook > header > tabs > tab.net-tab:checked,
        notebook > header > tabs > tab.net-tab:checked > label {
            color: #0b336b;
            background-color: rgba(28, 113, 216, 0.40);
            border-bottom: 3px solid #1c71d8;
        }
        """)
        screen = Gdk.Screen.get_default()
        if screen is not None:
            Gtk.StyleContext.add_provider_for_screen(
                screen, css_provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )

        # Notebook tabs for Packages vs Network (Static IP & Wi-Fi)
        notebook = Gtk.Notebook()
        self.notebook = notebook

        # Tab 1: Packages
        pkg_tab = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        pkg_tab.set_border_width(8)

        toolbar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        self.master_chk = Gtk.CheckButton(label="Select All")
        self.pentest_chk = Gtk.CheckButton(label="Include Pen-Test Tools")
        self.pentest_chk.set_active(init_pentest_b)
        self.dry_chk = Gtk.CheckButton(label="Dry Run (simulate only)")
        self.dry_chk.set_active(init_dry_b)
        self.sel_count_lbl = Gtk.Label(label="0 selected")
        self.sel_count_lbl.set_xalign(1)

        toolbar.pack_start(self.master_chk, False, False, 0)
        toolbar.pack_start(self.pentest_chk, False, False, 0)
        toolbar.pack_start(self.dry_chk, False, False, 0)
        toolbar.pack_end(self.sel_count_lbl, False, False, 0)
        pkg_tab.pack_start(toolbar, False, False, 0)

        self.store = Gtk.ListStore(bool, str, str, str)
        for p in core_pkgs:
            self.store.append([True, p, "APT", descriptions[p]])
        for p in pentest_pkgs:
            self.store.append([init_pentest_b, p, "APT (Pen-Test)", descriptions[p]])
        for p in pip_pkgs:
            self.store.append([True, p, "pip3", descriptions[p]])

        self.tree = Gtk.TreeView(model=self.store)
        self.tree.set_headers_visible(True)
        self.tree.set_grid_lines(Gtk.TreeViewGridLines.HORIZONTAL)

        toggle = Gtk.CellRendererToggle()
        toggle.set_property("xpad", 8)
        col_chk = Gtk.TreeViewColumn("Install", toggle, active=0)
        col_chk.set_fixed_width(68)
        col_chk.set_sizing(Gtk.TreeViewColumnSizing.FIXED)
        self.tree.append_column(col_chk)

        r_pkg = Gtk.CellRendererText()
        r_pkg.set_property("xpad", 8)
        r_pkg.set_property("ypad", 5)
        r_pkg.set_property("weight", Pango.Weight.BOLD)
        self.tree.append_column(Gtk.TreeViewColumn("Package", r_pkg, text=1))

        r_typ = Gtk.CellRendererText()
        r_typ.set_property("xpad", 8)
        r_typ.set_property("ypad", 5)
        self.tree.append_column(Gtk.TreeViewColumn("Source", r_typ, text=2))

        r_dsc = Gtk.CellRendererText()
        r_dsc.set_property("xpad", 8)
        r_dsc.set_property("ypad", 5)
        r_dsc.set_property("ellipsize", Pango.EllipsizeMode.END)
        col_dsc = Gtk.TreeViewColumn("Description", r_dsc, text=3)
        col_dsc.set_expand(True)
        self.tree.append_column(col_dsc)

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scroll.set_shadow_type(Gtk.ShadowType.IN)
        scroll.add(self.tree)
        pkg_tab.pack_start(scroll, True, True, 0)

        pkg_tab_lbl = Gtk.Label(label="Packages")
        notebook.append_page(pkg_tab, pkg_tab_lbl)
        pkg_tab_lbl.get_style_context().add_class("pkg-tab")
        if pkg_tab_lbl.get_parent() is not None:
            pkg_tab_lbl.get_parent().get_style_context().add_class("pkg-tab")
        pkg_tab_lbl.connect("parent-set", lambda w, _old: w.get_parent().get_style_context().add_class("pkg-tab") if w.get_parent() else None)

        # Tab 2: Network Interfaces (Static IP/GW/DNS & Wi-Fi Credentials)
        net_tab = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        net_tab.set_border_width(8)

        net_scroll = Gtk.ScrolledWindow()
        net_scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        net_vbox = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)

        init_static_map = parse_initial_static_net(init_static_net)
        init_wifi_map = parse_initial_wifi_creds(init_wifi_creds)

        # Static IP section for every detected network device
        static_frame = Gtk.Frame(label="Static IPv4, Gateway & DNS per Network Device")
        static_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        static_box.set_border_width(8)

        for dev in self.net_devices:
            iface = dev["iface"]
            kind_lbl = "Wi-Fi" if dev["is_wifi"] else "Ethernet"
            cur_ip_str = f" | Current IP: {dev['ipv4']}" if dev["ipv4"] else ""
            init_s = init_static_map.get(iface, {})

            row_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
            chk = Gtk.CheckButton(label=f"{iface} ({kind_lbl}, {dev['state']}{cur_ip_str})")
            chk.set_active(bool(init_s.get("enabled", False)))

            ip_entry = Gtk.Entry()
            ip_entry.set_width_chars(18)
            ip_entry.set_placeholder_text("IP/Prefix (e.g. 192.168.1.50/24)")
            ip_entry.set_text(init_s.get("ip", ""))
            ip_entry.set_sensitive(chk.get_active())

            gw_entry = Gtk.Entry()
            gw_entry.set_width_chars(15)
            gw_entry.set_placeholder_text("Gateway (e.g. 192.168.1.1)")
            gw_entry.set_text(init_s.get("gw", ""))
            gw_entry.set_sensitive(chk.get_active())

            dns_entry = Gtk.Entry()
            dns_entry.set_hexpand(True)
            dns_entry.set_placeholder_text("DNS (e.g. 1.1.1.1, 8.8.8.8)")
            dns_entry.set_text(init_s.get("dns", ""))
            dns_entry.set_sensitive(chk.get_active())

            def _toggle_static(b, w_ip=ip_entry, w_gw=gw_entry, w_dns=dns_entry):
                act = b.get_active()
                w_ip.set_sensitive(act)
                w_gw.set_sensitive(act)
                w_dns.set_sensitive(act)

            chk.connect("toggled", _toggle_static)

            row_box.pack_start(chk, False, False, 0)
            row_box.pack_start(ip_entry, False, False, 0)
            row_box.pack_start(gw_entry, False, False, 0)
            row_box.pack_start(dns_entry, True, True, 0)
            static_box.add(row_box)

            self.static_widgets[iface] = {
                "chk": chk,
                "ip": ip_entry,
                "gw": gw_entry,
                "dns": dns_entry,
                "is_wifi": dev["is_wifi"],
            }

        static_frame.add(static_box)
        net_vbox.pack_start(static_frame, False, False, 0)

        # Wi-Fi credentials section for Wi-Fi adapters found
        wifi_frame = Gtk.Frame(label="Wi-Fi Credentials for Detected Wi-Fi Adapters")
        wifi_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        wifi_box.set_border_width(8)

        wifi_devs = [d for d in self.net_devices if d["is_wifi"]]
        if not wifi_devs:
            no_wifi_lbl = Gtk.Label(label="No wireless adapters detected on this system.", xalign=0)
            wifi_box.add(no_wifi_lbl)
        else:
            for wdev in wifi_devs:
                wiface = wdev["iface"]
                init_w = init_wifi_map.get(wiface, {})

                wrow = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
                wchk = Gtk.CheckButton(label=f"{wiface} ({wdev['state']})")
                wchk.set_active(bool(init_w.get("enabled", False)))

                ssid_entry = Gtk.Entry()
                ssid_entry.set_width_chars(22)
                ssid_entry.set_placeholder_text("Wi-Fi SSID")
                ssid_entry.set_text(init_w.get("ssid", ""))
                ssid_entry.set_sensitive(wchk.get_active())

                psk_entry = Gtk.Entry()
                psk_entry.set_width_chars(24)
                psk_entry.set_visibility(False)
                psk_entry.set_invisible_char("•")
                psk_entry.set_placeholder_text("Wi-Fi Password (PSK)")
                psk_entry.set_text(init_w.get("psk", ""))
                psk_entry.set_sensitive(wchk.get_active())

                show_psk_chk = Gtk.CheckButton(label="Show")
                show_psk_chk.set_sensitive(wchk.get_active())

                def _toggle_wifi(b, s_ent=ssid_entry, p_ent=psk_entry, sh_chk=show_psk_chk):
                    act = b.get_active()
                    s_ent.set_sensitive(act)
                    p_ent.set_sensitive(act)
                    sh_chk.set_sensitive(act)

                def _toggle_psk_vis(b, p_ent=psk_entry):
                    p_ent.set_visibility(b.get_active())

                wchk.connect("toggled", _toggle_wifi)
                show_psk_chk.connect("toggled", _toggle_psk_vis)

                wrow.pack_start(wchk, False, False, 0)
                wrow.pack_start(ssid_entry, False, False, 0)
                wrow.pack_start(psk_entry, False, False, 0)
                wrow.pack_start(show_psk_chk, False, False, 0)
                wifi_box.add(wrow)

                self.wifi_widgets[wiface] = {
                    "chk": wchk,
                    "ssid": ssid_entry,
                    "psk": psk_entry,
                }

        wifi_frame.add(wifi_box)
        net_vbox.pack_start(wifi_frame, False, False, 0)

        net_scroll.add(net_vbox)
        net_tab.pack_start(net_scroll, True, True, 0)

        net_tab_lbl = Gtk.Label(label="Networking")
        self.net_tab_page_num = notebook.append_page(net_tab, net_tab_lbl)
        net_tab_lbl.get_style_context().add_class("net-tab")
        if net_tab_lbl.get_parent() is not None:
            net_tab_lbl.get_parent().get_style_context().add_class("net-tab")
        net_tab_lbl.connect("parent-set", lambda w, _old: w.get_parent().get_style_context().add_class("net-tab") if w.get_parent() else None)

        def _on_switch_page(_nb, _page_widget, page_num):
            if page_num == self.net_tab_page_num:
                self.net_tab_opened = True

        notebook.connect("switch-page", _on_switch_page)

        page.pack_start(notebook, True, True, 0)

        self.master_chk.connect("toggled", self._on_master_toggle)
        self.pentest_chk.connect("toggled", self._on_pentest_toggle)
        toggle.connect("toggled", self._on_row_toggle)
        self.tree.connect("row-activated", self._on_row_activate)
        self.extra_apt_entry.connect("changed", lambda _e: self._sync_selection_ui())
        self.extra_pip_entry.connect("changed", lambda _e: self._sync_selection_ui())

        btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        skip_btn = Gtk.Button(label="Skip / Cancel")
        self.run_btn = Gtk.Button(label="Run Setup")
        self.run_btn.get_style_context().add_class("suggested-action")

        skip_btn.connect("clicked", self._on_skip_clicked)
        self.run_btn.connect("clicked", self._on_run_clicked)

        btn_box.pack_end(self.run_btn, False, False, 0)
        btn_box.pack_end(skip_btn, False, False, 0)
        page.pack_start(btn_box, False, False, 0)

        self._sync_selection_ui()
        self.stack.add_named(page, "config")

    def _sync_selection_ui(self):
        total = len(self.store)
        checked = sum(1 for r in self.store if r[0])
        extra_apt_n = len(parse_pkg_tokens(self.extra_apt_entry.get_text()))
        extra_pip_n = len(parse_pkg_tokens(self.extra_pip_entry.get_text()))
        self.sel_count_lbl.set_text(f"{checked} base + {extra_apt_n} extra APT + {extra_pip_n} extra pip")

        self.master_chk.handler_block_by_func(self._on_master_toggle)
        if checked == 0:
            self.master_chk.set_inconsistent(False)
            self.master_chk.set_active(False)
        elif checked == total:
            self.master_chk.set_inconsistent(False)
            self.master_chk.set_active(True)
        else:
            self.master_chk.set_inconsistent(True)
        self.master_chk.handler_unblock_by_func(self._on_master_toggle)

    def _on_master_toggle(self, btn):
        btn.set_inconsistent(False)
        state = btn.get_active()
        for r in self.store:
            r[0] = state
        self._sync_selection_ui()

    def _on_pentest_toggle(self, btn):
        active = btn.get_active()
        for r in self.store:
            if r[2] == "APT (Pen-Test)":
                r[0] = active
        self._sync_selection_ui()

    def _on_row_toggle(self, _renderer, path):
        self.store[path][0] = not self.store[path][0]
        self._sync_selection_ui()

    def _on_row_activate(self, _tree, path, _col):
        self.store[path][0] = not self.store[path][0]
        self._sync_selection_ui()

    def _on_skip_clicked(self, _btn):
        self._stop_sudo_session()
        self.exit_code_result = 99
        Gtk.main_quit()

    def _collect_and_validate_network_configs(self):
        static_configs = []
        for iface, w in self.static_widgets.items():
            if not w["chk"].get_active():
                continue
            raw_ip = w["ip"].get_text().strip()
            raw_gw = w["gw"].get_text().strip()
            raw_dns = w["dns"].get_text().strip()
            try:
                ip_cidr = validate_ip_cidr(raw_ip)
                gw_ip = validate_ipv4_addr(raw_gw) if raw_gw else ""
                dns_list = validate_dns_list(raw_dns) if raw_dns else []
            except Exception as exc:
                raise ValueError(f"Invalid static network settings for {iface}: {exc}") from exc
            static_configs.append({
                "iface": iface,
                "ip_cidr": ip_cidr,
                "gateway": gw_ip,
                "dns": dns_list,
            })

        wifi_configs = []
        for iface, w in self.wifi_widgets.items():
            if not w["chk"].get_active():
                continue
            ssid = w["ssid"].get_text().strip()
            psk = w["psk"].get_text()
            if not ssid:
                raise ValueError(f"Wi-Fi SSID cannot be empty for {iface}.")
            if psk and len(psk) < 8:
                raise ValueError(f"Wi-Fi password for {iface} ({ssid}) must be at least 8 characters for WPA/WPA2.")
            wifi_configs.append({
                "iface": iface,
                "ssid": ssid,
                "psk": psk,
            })

        return static_configs, wifi_configs

    def _on_run_clicked(self, _btn):
        set_host = self.hostname_chk.get_active()
        target_host = self.hostname_entry.get_text().strip()
        if set_host and not HOSTNAME_RE.match(target_host):
            err = Gtk.MessageDialog(
                transient_for=self,
                modal=True,
                message_type=Gtk.MessageType.ERROR,
                buttons=Gtk.ButtonsType.OK,
                text="Invalid Hostname",
            )
            err.format_secondary_text(
                "Hostname must follow the rasli## format (for example: rasli01, rasli02)."
            )
            err.run()
            err.destroy()
            return

        try:
            static_configs, wifi_configs = self._collect_and_validate_network_configs()
        except ValueError as exc:
            err = Gtk.MessageDialog(
                transient_for=self,
                modal=True,
                message_type=Gtk.MessageType.ERROR,
                buttons=Gtk.ButtonsType.OK,
                text="Invalid Network Configuration",
            )
            err.format_secondary_text(str(exc))
            err.run()
            err.destroy()
            return

        if not self.net_tab_opened:
            net_prompt = Gtk.MessageDialog(
                transient_for=self,
                modal=True,
                message_type=Gtk.MessageType.QUESTION,
                buttons=Gtk.ButtonsType.NONE,
                text="Network & Wi-Fi Tab Not Opened Yet",
            )
            net_prompt.format_secondary_text(
                "You haven't opened the Network & Wi-Fi tab to configure static IPs or Wi-Fi adapter credentials yet. "
                "Would you like to check it before running setup?"
            )
            net_prompt.add_button("Run Setup Anyway", Gtk.ResponseType.NO)
            open_net_btn = net_prompt.add_button("Open Network & Wi-Fi Tab", Gtk.ResponseType.YES)
            open_net_btn.get_style_context().add_class("suggested-action")
            net_prompt.set_default_response(Gtk.ResponseType.YES)

            p_resp = net_prompt.run()
            net_prompt.destroy()
            if p_resp == Gtk.ResponseType.YES:
                if hasattr(self, "notebook"):
                    self.notebook.set_current_page(self.net_tab_page_num)
                self.net_tab_opened = True
                return

        dry_run = self.dry_chk.get_active()
        if not self._authenticate_sudo_gui(dry_run):
            self._stop_sudo_session()
            self.exit_code_result = 99
            Gtk.main_quit()
            return

        selected_apt = [r[1] for r in self.store if r[0] and r[2].startswith("APT")]
        selected_pip = [r[1] for r in self.store if r[0] and r[2] == "pip3"]
        extra_apt = parse_pkg_tokens(self.extra_apt_entry.get_text())
        extra_pip = parse_pkg_tokens(self.extra_pip_entry.get_text())

        all_apt = list(dict.fromkeys(selected_apt + extra_apt))
        all_pip = list(dict.fromkeys(selected_pip + extra_pip))

        self.console_buf.set_text("")
        self.progress.set_fraction(0.0)
        self.exec_status_lbl.set_text("Starting setup tasks...")
        self.stack.set_visible_child_name("exec")

        plan = {
            "set_hostname": set_host,
            "hostname": target_host,
            "dry_run": dry_run,
            "apt_pkgs": all_apt,
            "pip_pkgs": all_pip,
            "skip_preflight": skip_preflight_b,
            "static_configs": static_configs,
            "wifi_configs": wifi_configs,
        }
        self.worker_thread = threading.Thread(target=self._execute_plan, args=(plan,), daemon=True)
        self.worker_thread.start()

    def _build_exec_page(self):
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)

        self.exec_status_lbl = Gtk.Label(label="Preparing execution...")
        self.exec_status_lbl.set_xalign(0)
        page.pack_start(self.exec_status_lbl, False, False, 0)

        self.progress = Gtk.ProgressBar()
        self.progress.set_show_text(True)
        page.pack_start(self.progress, False, False, 0)

        self.console_buf = Gtk.TextBuffer()
        console_view = Gtk.TextView(buffer=self.console_buf)
        console_view.set_editable(False)
        console_view.set_cursor_visible(False)
        console_view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        console_view.override_font(Pango.FontDescription.from_string("Monospace 9.5"))

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scroll.set_shadow_type(Gtk.ShadowType.IN)
        scroll.add(console_view)
        page.pack_start(scroll, True, True, 0)

        self.stack.add_named(page, "exec")

    def _append_log(self, text):
        def ui_update():
            end_iter = self.console_buf.get_end_iter()
            self.console_buf.insert(end_iter, text)
            return False
        GLib.idle_add(ui_update)

    def _set_step_progress(self, fraction, status_text):
        def ui_update():
            self.progress.set_fraction(max(0.0, min(1.0, fraction)))
            self.progress.set_text(f"{int(round(max(0.0, min(1.0, fraction)) * 100))}%")
            self.exec_status_lbl.set_text(status_text)
            return False
        GLib.idle_add(ui_update)

    def _priv_prefix(self, dry_run):
        if euid == 0:
            return []
        if dry_run:
            return ["sudo", "-n"]
        return ["sudo"]

    def _run_cmd_stream(self, cmd, env_extra=None, heartbeat_label=None, heartbeat_interval=5.0):
        env = os.environ.copy()
        if env_extra:
            env.update(env_extra)
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            env=env,
        )
        assert proc.stdout is not None

        stop_hb = threading.Event()
        start_t = time.monotonic()
        hb_thread = None

        if heartbeat_label:
            def _heartbeat():
                spin = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
                idx = 0
                while not stop_hb.wait(heartbeat_interval):
                    elapsed = int(time.monotonic() - start_t)
                    glyph = spin[idx % len(spin)]
                    idx += 1
                    self._append_log(f"  {glyph} {heartbeat_label} ({elapsed}s elapsed)...\n")
            hb_thread = threading.Thread(target=_heartbeat, daemon=True)
            hb_thread.start()

        try:
            for line in proc.stdout:
                self._append_log(line)
        finally:
            stop_hb.set()
            if hb_thread is not None:
                hb_thread.join(timeout=1.0)
            proc.wait()

        return proc.returncode

    def _apply_network_settings(self, dry_run, static_configs, wifi_configs):
        if not static_configs and not wifi_configs:
            self._append_log("[NETWORK] No static IP or Wi-Fi changes requested.\n")
            return ("SKIPPED", "No changes")

        has_nmcli = shutil.which("nmcli") is not None
        ok = True
        actions_done = []

        # Apply Wi-Fi credentials first so static IP (if also set on same iface) applies cleanly
        for wcfg in wifi_configs:
            iface = wcfg["iface"]
            ssid = wcfg["ssid"]
            psk = wcfg["psk"]
            if dry_run:
                self._append_log(f"[DRY RUN] Would configure Wi-Fi on {iface}: SSID='{ssid}', psk={'<set>' if psk else '<open>'}\n")
                actions_done.append(f"Wi-Fi {iface}:{ssid}")
                continue

            self._append_log(f"Configuring Wi-Fi on {iface} for SSID '{ssid}'...\n")
            if has_nmcli:
                con_name = f"yardtech-{iface}-{ssid}"
                if psk:
                    cmd = (
                        f"nmcli connection delete {shlex.quote(con_name)} >/dev/null 2>&1 || true; "
                        f"nmcli device wifi connect {shlex.quote(ssid)} password {shlex.quote(psk)} ifname {shlex.quote(iface)} name {shlex.quote(con_name)}"
                    )
                else:
                    cmd = (
                        f"nmcli connection delete {shlex.quote(con_name)} >/dev/null 2>&1 || true; "
                        f"nmcli device wifi connect {shlex.quote(ssid)} ifname {shlex.quote(iface)} name {shlex.quote(con_name)}"
                    )
                rc = self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["bash", "-c", cmd],
                    heartbeat_label=f"Connecting {iface} to '{ssid}'",
                    heartbeat_interval=4.0,
                )
            else:
                wpa_conf = "/etc/wpa_supplicant/wpa_supplicant.conf"
                if psk:
                    wpa_block = f'\nnetwork={{\n    ssid="{ssid}"\n    psk="{psk}"\n}}\n'
                else:
                    wpa_block = f'\nnetwork={{\n    ssid="{ssid}"\n    key_mgmt=NONE\n}}\n'
                cmd = (
                    f"touch {shlex.quote(wpa_conf)} && chmod 600 {shlex.quote(wpa_conf)} && "
                    f"printf %s {shlex.quote(wpa_block)} >> {shlex.quote(wpa_conf)} && "
                    f"(wpa_cli -i {shlex.quote(iface)} reconfigure >/dev/null 2>&1 || true)"
                )
                rc = self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["bash", "-c", cmd],
                    heartbeat_label=f"Writing WPA config for {iface}",
                    heartbeat_interval=4.0,
                )

            if rc == 0:
                self._append_log(f"✅ Configured Wi-Fi on {iface} (SSID '{ssid}').\n")
                actions_done.append(f"Wi-Fi {iface}:{ssid}")
            else:
                self._append_log(f"❌ Failed configuring Wi-Fi on {iface} (SSID '{ssid}').\n")
                ok = False

        # Apply static IP / Gateway / DNS per interface
        for scfg in static_configs:
            iface = scfg["iface"]
            ip_cidr = scfg["ip_cidr"]
            gw = scfg["gateway"]
            dns_list = scfg["dns"]
            dns_joined = " ".join(dns_list)

            if dry_run:
                self._append_log(
                    f"[DRY RUN] Would set static IP on {iface}: addr={ip_cidr}, gw={gw or '<none>'}, dns={dns_joined or '<none>'}\n"
                )
                actions_done.append(f"Static {iface}:{ip_cidr}")
                continue

            self._append_log(
                f"Applying static IP on {iface}: addr={ip_cidr}, gw={gw or '<none>'}, dns={dns_joined or '<none>'}...\n"
            )
            if has_nmcli:
                con_name = f"yardtech-static-{iface}"
                parts = [
                    f"nmcli connection delete {shlex.quote(con_name)} >/dev/null 2>&1 || true",
                    f"nmcli connection add type ethernet ifname {shlex.quote(iface)} con-name {shlex.quote(con_name)} ipv4.method manual ipv4.addresses {shlex.quote(ip_cidr)}",
                ]
                if gw:
                    parts[-1] += f" ipv4.gateway {shlex.quote(gw)}"
                if dns_list:
                    parts[-1] += f" ipv4.dns {shlex.quote(','.join(dns_list))}"
                parts.append(f"nmcli connection up {shlex.quote(con_name)}")
                cmd = " && ".join(parts)
                rc = self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["bash", "-c", cmd],
                    heartbeat_label=f"Applying static IP on {iface}",
                    heartbeat_interval=4.0,
                )
            else:
                ip_only = ip_cidr.split("/")[0]
                parts = [
                    f"ip addr flush dev {shlex.quote(iface)}",
                    f"ip addr add {shlex.quote(ip_cidr)} dev {shlex.quote(iface)}",
                    f"ip link set dev {shlex.quote(iface)} up",
                ]
                if gw:
                    parts.append(f"ip route replace default via {shlex.quote(gw)} dev {shlex.quote(iface)}")
                if dns_list:
                    resolv_lines = "".join(f"nameserver {d}\\n" for d in dns_list)
                    parts.append(f"printf {shlex.quote(resolv_lines)} > /etc/resolv.conf")
                cmd = " && ".join(parts)
                rc = self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["bash", "-c", cmd],
                    heartbeat_label=f"Applying static IP on {iface}",
                    heartbeat_interval=4.0,
                )

            if rc == 0:
                self._append_log(f"✅ Applied static IP {ip_cidr} on {iface}.\n")
                actions_done.append(f"Static {iface}:{ip_cidr}")
            else:
                self._append_log(f"❌ Failed applying static IP on {iface}.\n")
                ok = False

        summary_detail = ", ".join(actions_done) if actions_done else "Configured"
        if dry_run:
            return ("DRY RUN", summary_detail)
        return ("PASS", summary_detail) if ok else ("FAIL", "One or more failed")

    def _execute_plan(self, plan):
        dry_run = plan["dry_run"]
        set_host = plan["set_hostname"]
        target_host = plan["hostname"]
        apt_pkgs = plan["apt_pkgs"]
        pip_pkgs = plan["pip_pkgs"]
        skip_pre = plan["skip_preflight"]
        static_configs = plan["static_configs"]
        wifi_configs = plan["wifi_configs"]

        results = []
        total_steps = 6
        step_idx = 0

        step_idx += 1
        self._set_step_progress((step_idx - 1) / total_steps, f"Step 1/{total_steps}: Network & preflight checks...")
        if skip_pre:
            self._append_log("[PREFLIGHT] Skipped (--no-preflight).\n")
            results.append(("Preflight", "SKIPPED", "Skipped by flag"))
        else:
            self._set_step_progress((step_idx - 0.5) / total_steps, f"Step 1/{total_steps}: Checking network connectivity...")
            net_rc = self._run_cmd_stream(
                ["bash", "-c", "ping -c1 -W3 8.8.8.8 >/dev/null 2>&1 || curl -fsI --max-time 5 https://deb.debian.org >/dev/null 2>&1"],
                heartbeat_label="Checking network connectivity",
                heartbeat_interval=3.0,
            )
            if net_rc == 0:
                self._append_log("✅ Network connectivity verified.\n")
                results.append(("Network Check", "PASS", "Reachable"))
            else:
                self._append_log("❌ Network connectivity check failed.\n")
                results.append(("Network Check", "FAIL", "No network"))

        step_idx += 1
        self._set_step_progress((step_idx - 1) / total_steps, f"Step 2/{total_steps}: Hostname configuration...")
        if not set_host:
            self._append_log("[HOSTNAME] Skipped (not enabled).\n")
            results.append(("Hostname", "SKIPPED", f"Kept {cur_hostname}"))
        elif dry_run:
            self._append_log(f"[DRY RUN] Would set hostname to '{target_host}' via hostnamectl and /etc/hosts.\n")
            results.append(("Hostname", "DRY RUN", f"-> {target_host}"))
        else:
            self._set_step_progress((step_idx - 0.5) / total_steps, f"Step 2/{total_steps}: Setting hostname to '{target_host}'...")
            self._append_log(f"Setting system hostname to '{target_host}'...\n")
            h_cmd = (
                f"hostnamectl set-hostname {shlex.quote(target_host)} && "
                f"if grep -qE '^127\\.0\\.1\\.1[[:space:]]' /etc/hosts; then "
                f"sed -i -E 's/^127\\.0\\.1\\.1[[:space:]].*/127.0.1.1\\t{target_host}/' /etc/hosts; "
                f"else printf '127.0.1.1\\t%s\\n' {shlex.quote(target_host)} >> /etc/hosts; fi"
            )
            rc = self._run_cmd_stream(
                self._priv_prefix(dry_run) + ["bash", "-c", h_cmd],
                heartbeat_label=f"Applying hostname '{target_host}'",
                heartbeat_interval=3.0,
            )
            if rc == 0:
                self._append_log(f"✅ Hostname set to '{target_host}'.\n")
                results.append(("Hostname", "PASS", f"-> {target_host}"))
            else:
                self._append_log(f"❌ Failed to set hostname to '{target_host}'.\n")
                results.append(("Hostname", "FAIL", f"Failed ({target_host})"))

        step_idx += 1
        self._set_step_progress((step_idx - 1) / total_steps, f"Step 3/{total_steps}: Static IP & Wi-Fi configuration...")
        net_st, net_det = self._apply_network_settings(dry_run, static_configs, wifi_configs)
        results.append(("Static IP & Wi-Fi", net_st, net_det))

        step_idx += 1
        self._set_step_progress((step_idx - 1) / total_steps, f"Step 4/{total_steps}: APT packages...")
        if not apt_pkgs:
            self._append_log("[APT] No APT packages selected.\n")
            results.append(("APT Packages", "SKIPPED", "None selected"))
        elif dry_run:
            self._append_log(f"[DRY RUN] Would update APT and install ({len(apt_pkgs)}): {' '.join(apt_pkgs)}\n")
            results.append(("APT Packages", "DRY RUN", f"{len(apt_pkgs)} packages"))
        else:
            if not skip_pre:
                self._set_step_progress((step_idx - 0.8) / total_steps, f"Step 4/{total_steps}: Refreshing APT package index...")
                self._append_log("Refreshing APT index...\n")
                self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "update", "-y"],
                    heartbeat_label="Refreshing APT package lists",
                    heartbeat_interval=5.0,
                )
                self._set_step_progress((step_idx - 0.6) / total_steps, f"Step 4/{total_steps}: Upgrading existing APT packages...")
                self._append_log("Upgrading existing APT packages...\n")
                self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "upgrade", "-y"],
                    heartbeat_label="Upgrading existing APT packages",
                    heartbeat_interval=5.0,
                )

            self._set_step_progress((step_idx - 0.4) / total_steps, f"Step 4/{total_steps}: Verifying APT package availability...")
            valid_apt = []
            total_check = max(1, len(apt_pkgs))
            for idx_a, p in enumerate(apt_pkgs, start=1):
                chk = subprocess.run(["apt-cache", "show", p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
                if chk.returncode == 0:
                    valid_apt.append(p)
                else:
                    self._append_log(f"⚠️  APT package not found in cache, skipping: {p}\n")
                if idx_a == total_check or idx_a % 5 == 0:
                    self._append_log(f"  Checked APT cache for {idx_a}/{total_check} requested packages...\n")

            if "wireshark" in valid_apt:
                self._append_log("Pre-seeding wireshark-common setuid configuration...\n")
                self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["bash", "-c", "echo 'wireshark-common/install-setuid boolean true' | debconf-set-selections"],
                    heartbeat_label="Configuring wireshark-common",
                    heartbeat_interval=4.0,
                )

            if valid_apt:
                self._set_step_progress((step_idx - 0.25) / total_steps, f"Step 4/{total_steps}: Installing {len(valid_apt)} APT packages...")
                self._append_log(f"Installing {len(valid_apt)} APT packages: {' '.join(valid_apt)}\n")
                rc = self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "install", "-y", "--no-install-recommends"] + valid_apt,
                    heartbeat_label=f"Installing {len(valid_apt)} APT packages",
                    heartbeat_interval=5.0,
                )
                if rc == 0:
                    self._append_log(f"✅ Installed APT packages: {' '.join(valid_apt)}\n")
                    results.append(("APT Packages", "PASS", f"{len(valid_apt)} installed"))
                else:
                    self._append_log("❌ APT installation encountered errors.\n")
                    results.append(("APT Packages", "FAIL", "Install error"))
            else:
                self._append_log("⚠️  No valid APT packages to install.\n")
                results.append(("APT Packages", "SKIPPED", "0 valid in cache"))

        step_idx += 1
        self._set_step_progress((step_idx - 1) / total_steps, f"Step 5/{total_steps}: Python (pip3) packages...")
        if not pip_pkgs:
            self._append_log("[PIP] No pip packages selected.\n")
            results.append(("pip3 Packages", "SKIPPED", "None selected"))
        elif dry_run:
            self._append_log(f"[DRY RUN] Would install pip3 packages ({len(pip_pkgs)}): {' '.join(pip_pkgs)}\n")
            results.append(("pip3 Packages", "DRY RUN", f"{len(pip_pkgs)} packages"))
        else:
            pip_ok = True
            if not shutil.which("pip3"):
                self._set_step_progress((step_idx - 0.85) / total_steps, f"Step 5/{total_steps}: Installing python3-pip...")
                self._append_log("pip3 not found; installing python3-pip...\n")
                self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "install", "-y", "python3-pip"],
                    heartbeat_label="Installing python3-pip",
                    heartbeat_interval=5.0,
                )

            self._append_log("Upgrading pip (timeout 120s)...\n")
            self._set_step_progress((step_idx - 0.75) / total_steps, f"Step 5/{total_steps}: Upgrading pip3...")
            self._run_cmd_stream(
                self._priv_prefix(dry_run) + [
                    "bash", "-c",
                    "timeout 120s pip3 install --no-input --upgrade pip --break-system-packages 2>/dev/null || "
                    "timeout 120s pip3 install --no-input --upgrade pip || true"
                ],
                heartbeat_label="Still upgrading pip3",
                heartbeat_interval=5.0,
            )
            total_pip = max(1, len(pip_pkgs))
            for idx_p, p in enumerate(pip_pkgs, start=1):
                sub_frac = (step_idx - 1) + 0.2 + (0.75 * (idx_p - 1) / total_pip)
                self._set_step_progress(sub_frac / total_steps, f"Step 5/{total_steps}: Installing pip3 '{p}' ({idx_p}/{total_pip})...")
                self._append_log(f"Installing pip3 package '{p}' ({idx_p}/{total_pip}, timeout 300s)...\n")
                q_pkg = shlex.quote(p)
                pip_cmd = (
                    f"if timeout 300s pip3 install --no-input --prefer-binary --upgrade {q_pkg} --break-system-packages; then "
                    f"  exit 0; "
                    f"elif timeout 300s pip3 install --no-input --upgrade {q_pkg} --break-system-packages; then "
                    f"  exit 0; "
                    f"elif timeout 300s pip3 install --no-input --prefer-binary --upgrade {q_pkg}; then "
                    f"  exit 0; "
                    f"else "
                    f"  timeout 300s pip3 install --no-input --upgrade {q_pkg}; "
                    f"fi"
                )
                rc = self._run_cmd_stream(
                    self._priv_prefix(dry_run) + ["bash", "-c", pip_cmd],
                    heartbeat_label=f"Installing pip3 '{p}'",
                    heartbeat_interval=5.0,
                )
                if rc == 124:
                    pip_ok = False
                    self._append_log(f"⏱️  Timed out installing pip package: {p}\n")
                elif rc != 0:
                    pip_ok = False
                    self._append_log(f"❌ Failed pip package: {p}\n")
            if pip_ok:
                self._append_log(f"✅ Installed pip3 packages: {' '.join(pip_pkgs)}\n")
                results.append(("pip3 Packages", "PASS", f"{len(pip_pkgs)} installed"))
            else:
                results.append(("pip3 Packages", "FAIL", "One or more failed"))

        step_idx += 1
        self._set_step_progress((step_idx - 1) / total_steps, f"Step 6/{total_steps}: APT cleanup...")
        if dry_run:
            self._append_log("[DRY RUN] Would run apt-get autoremove -y && apt-get clean.\n")
            results.append(("Cleanup", "DRY RUN", "Simulated"))
        else:
            self._set_step_progress((step_idx - 0.5) / total_steps, f"Step 6/{total_steps}: Cleaning up unused APT packages and cache...")
            self._append_log("Running APT autoremove and cache cleanup...\n")
            rc = self._run_cmd_stream(
                self._priv_prefix(dry_run) + ["bash", "-c", "DEBIAN_FRONTEND=noninteractive apt-get autoremove -y && DEBIAN_FRONTEND=noninteractive apt-get clean"],
                heartbeat_label="Cleaning up APT packages and cache",
                heartbeat_interval=4.0,
            )
            if rc == 0:
                self._append_log("✅ APT cleanup complete.\n")
                results.append(("Cleanup", "PASS", "Cleaned"))
            else:
                self._append_log("⚠️  APT cleanup completed with warnings.\n")
                results.append(("Cleanup", "WARN", "Warnings"))

        self._set_step_progress(1.0, "Completed.")
        GLib.idle_add(self._show_summary, results)

    def _build_summary_page(self):
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)

        hdr = Gtk.Label()
        hdr.set_xalign(0)
        hdr.set_markup(
            "<span size='large'><b>YardTech Rascli — Execution Summary</b></span>\n"
            f"<span size='small'>Log file: {GLib.markup_escape_text(logfile_path)}</span>"
        )
        page.pack_start(hdr, False, False, 0)

        self.sum_store = Gtk.ListStore(str, str, str)
        tv = Gtk.TreeView(model=self.sum_store)
        tv.set_headers_visible(True)
        tv.set_grid_lines(Gtk.TreeViewGridLines.HORIZONTAL)

        for idx, title in enumerate(["Step", "Status", "Details"]):
            r = Gtk.CellRendererText()
            r.set_property("xpad", 8)
            r.set_property("ypad", 5)
            col = Gtk.TreeViewColumn(title, r, text=idx)
            if idx == 2:
                col.set_expand(True)
            tv.append_column(col)

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scroll.set_shadow_type(Gtk.ShadowType.IN)
        scroll.add(tv)
        page.pack_start(scroll, True, True, 0)

        btn_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        back_btn = Gtk.Button(label="Return to Main Window")
        close_btn = Gtk.Button(label="Close")
        close_btn.get_style_context().add_class("suggested-action")

        back_btn.connect("clicked", lambda _b: self.stack.set_visible_child_name("config"))
        close_btn.connect("clicked", self._on_close_summary)

        btn_row.pack_end(close_btn, False, False, 0)
        btn_row.pack_end(back_btn, False, False, 0)
        page.pack_start(btn_row, False, False, 0)

        self.stack.add_named(page, "summary")

    def _send_finish_notification(self, has_fail):
        summary_title = (
            "YardTech Rascli Setup — Completed with Errors"
            if has_fail
            else "YardTech Rascli Setup Finished"
        )
        summary_body = (
            f"Finished with errors. See log: {logfile_path}"
            if has_fail
            else f"All selected setup steps completed. Log: {logfile_path}"
        )

        try:
            from gi.repository import Gio
            app = Gio.Application.get_default()
            if app is not None:
                notif = Gio.Notification.new(summary_title)
                notif.set_body(summary_body)
                app.send_notification("yardtech-rascli-finished", notif)
        except Exception:
            pass

        if shutil.which("notify-send"):
            subprocess.Popen(
                ["notify-send", summary_title, summary_body],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

    def _show_summary(self, results):
        self.sum_store.clear()
        has_fail = False
        for step, status, details in results:
            if status == "FAIL":
                has_fail = True
            self.sum_store.append([step, status, details])
        self.exit_code_result = 1 if has_fail else 0
        self.stack.set_visible_child_name("summary")
        self._send_finish_notification(has_fail)

        done_dlg = Gtk.MessageDialog(
            transient_for=self,
            modal=True,
            message_type=Gtk.MessageType.WARNING if has_fail else Gtk.MessageType.INFO,
            buttons=Gtk.ButtonsType.NONE,
            text="Setup Finished with Errors" if has_fail else "Setup Finished",
        )
        done_dlg.format_secondary_text(
            "One or more steps reported errors. Would you like to return to the main window?"
            if has_fail
            else "All selected tasks have finished. Would you like to return to the main window?"
        )
        done_dlg.add_button("Stay on Summary", Gtk.ResponseType.CANCEL)
        main_btn = done_dlg.add_button("Return to Main Window", Gtk.ResponseType.OK)
        main_btn.get_style_context().add_class("suggested-action")
        done_dlg.set_default_response(Gtk.ResponseType.OK)

        resp = done_dlg.run()
        done_dlg.destroy()
        if resp == Gtk.ResponseType.OK:
            self.stack.set_visible_child_name("config")
        return False

    def _on_close_summary(self, _btn):
        self._stop_sudo_session()
        Gtk.main_quit()

win = RascliWorkbenchWindow()
win.show_all()
Gtk.main()
sys.exit(win.exit_code_result)
PY
}

# =============================================================================
# CLI MODE FLOW (HOSTNAME + NETWORK/WIFI + EXTRA PACKAGES + PACKAGE SELECTION)
# =============================================================================
parse_tokens_cli() {
  local raw="$1"
  python3 - "$raw" <<'PY'
import re, sys
seen = set()
for tok in re.split(r"[\s,]+", sys.argv[1].strip()):
    tok = tok.strip()
    if tok and tok not in seen:
        seen.add(tok)
        print(tok)
PY
}

validate_hostname_cli() {
  local h="$1"
  [[ "$h" =~ ^rascli[0-9]{2}$ ]]
}

list_ifaces_cli() {
  for d in /sys/class/net/*; do
    [ -e "$d" ] || continue
    local name
    name="$(basename "$d")"
    [ "$name" = "lo" ] && continue
    echo "$name"
  done
}

is_wifi_iface_cli() {
  local iface="$1"
  [ -d "/sys/class/net/${iface}/wireless" ] || [ -d "/sys/class/net/${iface}/phy80211" ] || \
    (command -v iw >/dev/null 2>&1 && iw dev "$iface" info >/dev/null 2>&1)
}

apply_network_cli() {
  local static_raw="$1"
  local wifi_raw="$2"

  python3 - "$static_raw" "$wifi_raw" "$DRY_RUN" <<'PY'
import ipaddress
import re
import shlex
import shutil
import subprocess
import sys

static_raw, wifi_raw, dry_flag = sys.argv[1:4]
dry_run = dry_flag == "1"
has_nmcli = shutil.which("nmcli") is not None

def run_cmd(cmd_str):
    if dry_run:
        print(f"[DRY RUN] {cmd_str}")
        return 0
    return subprocess.run(["bash", "-c", cmd_str], check=False).returncode

# Parse and apply Wi-Fi credentials: iface:ssid:password;...
if wifi_raw.strip():
    for entry in wifi_raw.split(";"):
        entry = entry.strip()
        if not entry:
            continue
        parts = entry.split(":", 2)
        if len(parts) < 2 or not parts[0].strip() or not parts[1].strip():
            print(f"❌ Invalid Wi-Fi entry '{entry}'. Expected iface:ssid:password", file=sys.stderr)
            sys.exit(1)
        iface = parts[0].strip()
        ssid = parts[1].strip()
        psk = parts[2] if len(parts) > 2 else ""
        if psk and len(psk) < 8:
            print(f"❌ Wi-Fi password for '{ssid}' must be at least 8 characters.", file=sys.stderr)
            sys.exit(1)
        if has_nmcli:
            con_name = f"yardtech-{iface}-{ssid}"
            if psk:
                cmd = (
                    f"nmcli connection delete {shlex.quote(con_name)} >/dev/null 2>&1 || true && "
                    f"nmcli device wifi connect {shlex.quote(ssid)} password {shlex.quote(psk)} ifname {shlex.quote(iface)} name {shlex.quote(con_name)}"
                )
            else:
                cmd = (
                    f"nmcli connection delete {shlex.quote(con_name)} >/dev/null 2>&1 || true && "
                    f"nmcli device wifi connect {shlex.quote(ssid)} ifname {shlex.quote(iface)} name {shlex.quote(con_name)}"
                )
        else:
            wpa_conf = "/etc/wpa_supplicant/wpa_supplicant.conf"
            block = f'\nnetwork={{\n    ssid="{ssid}"\n    psk="{psk}"\n}}\n' if psk else f'\nnetwork={{\n    ssid="{ssid}"\n    key_mgmt=NONE\n}}\n'
            cmd = (
                f"touch {shlex.quote(wpa_conf)} && chmod 600 {shlex.quote(wpa_conf)} && "
                f"printf %s {shlex.quote(block)} >> {shlex.quote(wpa_conf)} && "
                f"(wpa_cli -i {shlex.quote(iface)} reconfigure >/dev/null 2>&1 || true)"
            )
        rc = run_cmd(cmd)
        if rc != 0:
            print(f"❌ Failed configuring Wi-Fi on {iface} (SSID '{ssid}')", file=sys.stderr)
            sys.exit(1)
        print(f"✅ Configured Wi-Fi on {iface} (SSID '{ssid}')")

# Parse and apply Static IP/GW/DNS: iface=ip[/prefix],gw,dns1[ dns2];...
if static_raw.strip():
    for entry in static_raw.split(";"):
        entry = entry.strip()
        if not entry or "=" not in entry:
            continue
        iface, rest = entry.split("=", 1)
        iface = iface.strip()
        parts = [p.strip() for p in rest.split(",")]
        raw_ip = parts[0] if len(parts) > 0 else ""
        raw_gw = parts[1] if len(parts) > 1 else ""
        raw_dns = parts[2] if len(parts) > 2 else ""

        try:
            if "/" in raw_ip:
                net_obj = ipaddress.ip_interface(raw_ip)
                if net_obj.version != 4:
                    raise ValueError("IPv4 only")
                ip_cidr = str(net_obj.with_prefixlen)
            else:
                ip_cidr = f"{ipaddress.IPv4Address(raw_ip)}/24"
            gw_ip = str(ipaddress.IPv4Address(raw_gw)) if raw_gw else ""
            dns_list = [str(ipaddress.IPv4Address(d)) for d in re.split(r"[\s]+", raw_dns.strip()) if d.strip()]
        except Exception as exc:
            print(f"❌ Invalid static network spec '{entry}': {exc}", file=sys.stderr)
            sys.exit(1)

        if has_nmcli:
            con_name = f"yardtech-static-{iface}"
            c_parts = [
                f"nmcli connection delete {shlex.quote(con_name)} >/dev/null 2>&1 || true",
                f"nmcli connection add type ethernet ifname {shlex.quote(iface)} con-name {shlex.quote(con_name)} ipv4.method manual ipv4.addresses {shlex.quote(ip_cidr)}",
            ]
            if gw_ip:
                c_parts[-1] += f" ipv4.gateway {shlex.quote(gw_ip)}"
            if dns_list:
                c_parts[-1] += f" ipv4.dns {shlex.quote(','.join(dns_list))}"
            c_parts.append(f"nmcli connection up {shlex.quote(con_name)}")
            cmd = " && ".join(c_parts)
        else:
            c_parts = [
                f"ip addr flush dev {shlex.quote(iface)}",
                f"ip addr add {shlex.quote(ip_cidr)} dev {shlex.quote(iface)}",
                f"ip link set dev {shlex.quote(iface)} up",
            ]
            if gw_ip:
                c_parts.append(f"ip route replace default via {shlex.quote(gw_ip)} dev {shlex.quote(iface)}")
            if dns_list:
                resolv = "".join(f"nameserver {d}\\n" for d in dns_list)
                c_parts.append(f"printf {shlex.quote(resolv)} > /etc/resolv.conf")
            cmd = " && ".join(c_parts)

        rc = run_cmd(cmd)
        if rc != 0:
            print(f"❌ Failed applying static IP on {iface}", file=sys.stderr)
            sys.exit(1)
        print(f"✅ Applied static IP {ip_cidr} on {iface}")
PY
}

if can_use_gtk; then
  gui_rc=0
  run_full_gtk_workbench || gui_rc=$?
  exit "$gui_rc"
fi

priv_rc=0
ensure_privileges || priv_rc=$?
if [ "$priv_rc" -eq 99 ]; then
  echo "Cancelled."
  exit 99
elif [ "$priv_rc" -ne 0 ]; then
  exit "$priv_rc"
fi

if [ -z "$NEW_HOSTNAME" ] && [ -t 0 ]; then
  cur_h="$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo "")"
  read -r -p "Set new hostname (rasli##)? Current [${cur_h}] (leave blank to keep): " prompt_h
  NEW_HOSTNAME="${prompt_h// /}"
fi

if [ -n "$NEW_HOSTNAME" ]; then
  if ! validate_hostname_cli "$NEW_HOSTNAME"; then
    echo "❌ Invalid hostname '$NEW_HOSTNAME'. Must match rasli## (e.g. rasli01)." >&2
    exit 1
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[DRY RUN] Would set hostname to '$NEW_HOSTNAME'"
  else
    run_priv hostnamectl set-hostname "$NEW_HOSTNAME"
    if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
      run_priv sed -i -E "s/^127\\.0\\.1\\.1[[:space:]].*/127.0.1.1\t${NEW_HOSTNAME}/" /etc/hosts
    else
      printf '127.0.1.1\t%s\n' "$NEW_HOSTNAME" | run_priv tee -a /etc/hosts >/dev/null
    fi
    echo "✅ Hostname updated to '$NEW_HOSTNAME'."
  fi
fi

# Interactive CLI prompts for static IP per network device and Wi-Fi credentials per Wi-Fi adapter
if [ -z "$STATIC_NET_RAW" ] && [ -t 0 ]; then
  mapfile -t _IFACES < <(list_ifaces_cli)
  _COLLECTED_STATIC=()
  for _ifc in "${_IFACES[@]}"; do
    read -r -p "Configure static IP for $_ifc? [y/N]: " _ans
    if [[ "${_ans:-}" =~ ^[Yy]$ ]]; then
      read -r -p "  IP/prefix (e.g. 192.168.1.50/24): " _ip
      read -r -p "  Gateway (e.g. 192.168.1.1, blank if none): " _gw
      read -r -p "  DNS servers (space-separated, e.g. 1.1.1.1 8.8.8.8): " _dns
      if [ -n "$_ip" ]; then
        _COLLECTED_STATIC+=("${_ifc}=${_ip},${_gw},${_dns}")
      fi
    fi
  done
  if [ "${#_COLLECTED_STATIC[@]}" -gt 0 ]; then
    IFS=';' read -r STATIC_NET_RAW <<< "${_COLLECTED_STATIC[*]}"
  fi
fi

if [ -z "$WIFI_CREDS_RAW" ] && [ -t 0 ]; then
  mapfile -t _IFACES < <(list_ifaces_cli)
  _COLLECTED_WIFI=()
  for _ifc in "${_IFACES[@]}"; do
    if is_wifi_iface_cli "$_ifc"; then
      read -r -p "Configure Wi-Fi credentials for $_ifc? [y/N]: " _wans
      if [[ "${_wans:-}" =~ ^[Yy]$ ]]; then
        read -r -p "  Wi-Fi SSID: " _ssid
        read -r -s -p "  Wi-Fi Password (blank for open): " _psk
        echo ""
        if [ -n "$_ssid" ]; then
          _COLLECTED_WIFI+=("${_ifc}:${_ssid}:${_psk}")
        fi
      fi
    fi
  done
  if [ "${#_COLLECTED_WIFI[@]}" -gt 0 ]; then
    IFS=';' read -r WIFI_CREDS_RAW <<< "${_COLLECTED_WIFI[*]}"
  fi
fi

if [ -n "$STATIC_NET_RAW" ] || [ -n "$WIFI_CREDS_RAW" ]; then
  echo "Applying network and Wi-Fi configurations..."
  if [ "$DRY_RUN" -eq 1 ]; then
    apply_network_cli "$STATIC_NET_RAW" "$WIFI_CREDS_RAW"
  else
    run_priv bash -c "$(declare -f apply_network_cli); apply_network_cli $(printf '%q' "$STATIC_NET_RAW") $(printf '%q' "$WIFI_CREDS_RAW")"
  fi
fi

if [ -z "$EXTRA_APT_RAW" ] && [ -t 0 ]; then
  read -r -p "Additional APT packages (space/comma separated, or blank): " EXTRA_APT_RAW
fi
if [ -z "$EXTRA_PIP_RAW" ] && [ -t 0 ]; then
  read -r -p "Additional pip3 packages (space/comma separated, or blank): " EXTRA_PIP_RAW
fi

EXTRA_APT=()
EXTRA_PIP=()
if [ -n "$EXTRA_APT_RAW" ]; then
  mapfile -t EXTRA_APT < <(parse_tokens_cli "$EXTRA_APT_RAW")
fi
if [ -n "$EXTRA_PIP_RAW" ]; then
  mapfile -t EXTRA_PIP < <(parse_tokens_cli "$EXTRA_PIP_RAW")
fi

run_step_heartbeat() {
  local label="$1"
  shift
  local start_s=$SECONDS
  local hb_pid=""
  (
    while true; do
      sleep 5
      echo "  ... $label ($((SECONDS - start_s))s elapsed)"
    done
  ) &
  hb_pid=$!
  local rc=0
  "$@" || rc=$?
  kill "$hb_pid" >/dev/null 2>&1 || true
  wait "$hb_pid" 2>/dev/null || true
  return "$rc"
}

if [ "$SKIP_PREFLIGHT" -eq 0 ]; then
  echo "Checking network connectivity..."
  if ! run_step_heartbeat "checking network connectivity" bash -c "ping -c1 -W3 8.8.8.8 >/dev/null 2>&1 || curl -fsI --max-time 5 https://deb.debian.org >/dev/null 2>&1"; then
    echo "❌ No network connectivity detected. Aborting." >&2
    exit 2
  fi
  echo "✅ Network connectivity verified."
  if [ "$DRY_RUN" -eq 0 ]; then
    echo "Refreshing APT package index..."
    run_step_heartbeat "refreshing APT package index" run_priv env DEBIAN_FRONTEND=noninteractive apt-get update -qq || {
      echo "❌ Failed to update APT package lists." >&2
      exit 1
    }
  fi
fi

package_exists() {
  apt-cache show "$1" >/dev/null 2>&1
}

BASE_APT=("${APT_CORE_PACKAGES[@]}")
if [ "$INCLUDE_PENTEST" -eq 1 ]; then
  BASE_APT+=("${PENTEST_PACKAGES[@]}")
else
  echo "Pen-testing tools not included. Pass --pen-test to include them."
fi

ALL_APT=("${BASE_APT[@]}")
for ep in "${EXTRA_APT[@]}"; do
  if [[ ! " ${ALL_APT[*]} " =~ [[:space:]]${ep}[[:space:]] ]]; then
    ALL_APT+=("$ep")
  fi
done

VALID_APT=()
MISSING_APT=()
for pkg in "${ALL_APT[@]}"; do
  if [ "$SKIP_PREFLIGHT" -eq 1 ] || package_exists "$pkg"; then
    VALID_APT+=("$pkg")
  else
    MISSING_APT+=("$pkg")
    echo "⚠️  Package '$pkg' not found in apt cache. Skipping."
  fi
done

ALL_PIP=("${PIP_PACKAGES[@]}")
for pp in "${EXTRA_PIP[@]}"; do
  if [[ ! " ${ALL_PIP[*]} " =~ [[:space:]]${pp}[[:space:]] ]]; then
    ALL_PIP+=("$pp")
  fi
done

echo ""
echo "======================================================================"
echo "YARDTECH RASCLI EXECUTION PLAN"
echo "Mode: $([ "$DRY_RUN" -eq 1 ] && echo "DRY RUN (simulation only)" || echo "LIVE INSTALL")"
echo "APT packages (${#VALID_APT[@]}): ${VALID_APT[*]:-<none>}"
echo "pip packages (${#ALL_PIP[@]}): ${ALL_PIP[*]:-<none>}"
echo "Log file: $LOGFILE"
echo "======================================================================"
echo ""

if [ "$DRY_RUN" -eq 1 ]; then
  echo "[DRY RUN] Would run apt-get update && apt-get upgrade -y"
  echo "[DRY RUN] Would install APT packages: ${VALID_APT[*]:-<none>}"
  echo "[DRY RUN] Would install pip packages: ${ALL_PIP[*]:-<none>}"
  echo "[DRY RUN] Would run apt-get autoremove -y && apt-get clean"
  echo "✅ Dry-run complete. No changes were made."
  exit 0
fi

failed_steps=0
passed_steps=0

if [ "$SKIP_PREFLIGHT" -eq 0 ]; then
  echo "Upgrading existing APT packages..."
  if run_step_heartbeat "upgrading APT packages" run_priv env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y; then
    echo "✅ APT upgrade completed."
    ((passed_steps++))
  else
    echo "❌ APT upgrade encountered errors."
    ((failed_steps++))
  fi
fi

for wpkg in "${VALID_APT[@]}"; do
  if [ "$wpkg" = "wireshark" ]; then
    echo "wireshark-common/install-setuid boolean true" | run_priv debconf-set-selections || true
    break
  fi
done

if [ "${#VALID_APT[@]}" -gt 0 ]; then
  echo "Installing selected APT packages..."
  if run_step_heartbeat "installing ${#VALID_APT[@]} APT packages" run_priv env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${VALID_APT[@]}"; then
    echo "✅ Selected APT packages installed."
    ((passed_steps++))
  else
    echo "❌ One or more APT packages failed to install."
    ((failed_steps++))
  fi
fi

if [ "${#ALL_PIP[@]}" -gt 0 ]; then
  if ! command -v pip3 >/dev/null 2>&1; then
    echo "Installing python3-pip..."
    run_priv env DEBIAN_FRONTEND=noninteractive apt-get install -y python3-pip || true
  fi
  run_pip_with_feedback() {
    local label="$1"
    local cmd_str="$2"
    local start_s=$SECONDS
    local hb_pid=""
    (
      while true; do
        sleep 6
        echo "  ... $label ($((SECONDS - start_s))s elapsed)"
      done
    ) &
    hb_pid=$!
    local rc=0
    run_priv bash -c "$cmd_str" || rc=$?
    kill "$hb_pid" >/dev/null 2>&1 || true
    wait "$hb_pid" 2>/dev/null || true
    return "$rc"
  }

  if command -v pip3 >/dev/null 2>&1; then
    echo "Upgrading pip (timeout 120s)..."
    run_pip_with_feedback "upgrading pip3" "timeout 120s pip3 install --no-input --upgrade pip --break-system-packages 2>/dev/null || timeout 120s pip3 install --no-input --upgrade pip || true" || true
    for pkg in "${ALL_PIP[@]}"; do
      echo "Installing pip3 package '$pkg' (timeout 300s)..."
      if run_pip_with_feedback "installing pip3 '$pkg'" "timeout 300s pip3 install --no-input --prefer-binary --upgrade '$pkg' --break-system-packages 2>/dev/null || timeout 300s pip3 install --no-input --upgrade '$pkg' --break-system-packages 2>/dev/null || timeout 300s pip3 install --no-input --prefer-binary --upgrade '$pkg' || timeout 300s pip3 install --no-input --upgrade '$pkg'"; then
        echo "✅ Installed pip package: $pkg"
        ((passed_steps++))
      else
        echo "❌ Failed or timed out installing pip package: $pkg"
        ((failed_steps++))
      fi
    done
  else
    echo "❌ pip3 unavailable; skipped pip packages."
    ((failed_steps++))
  fi
fi

echo "Cleaning up unused APT packages and cache..."
if run_step_heartbeat "cleaning up APT cache and packages" bash -c "DEBIAN_FRONTEND=noninteractive apt-get autoremove -y && DEBIAN_FRONTEND=noninteractive apt-get clean"; then
  echo "✅ Cleanup completed."
  ((passed_steps++))
else
  echo "⚠️  Cleanup completed with warnings."
fi

echo ""
echo "======================================================================"
echo "YARDTECH RASCLI SUMMARY — $(date)"
echo "Passed steps: $passed_steps | Failed steps: $failed_steps"
echo "Full log saved to: $LOGFILE"
echo "======================================================================"

if (( failed_steps > 0 )); then
  exit 1
fi

echo "✅ YardTech rascli setup complete!"
exit 0
