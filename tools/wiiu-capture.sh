#!/usr/bin/env bash
# wiiu-capture.sh — capture and diagnose Wii U network/TLS traffic on a Linux gateway.
#
# Usage:  sudo ./wiiu-capture.sh [interface] [wiiu-ip-or-mac]
#   - Both arguments are optional; the script will help you pick them.
#   - Start it, reproduce the error on the Wii U (open Miiverse / YouTube),
#     wait for 102-2135, then press Ctrl-C. A report is printed and saved.
#
# Needs: tcpdump, tshark (wireshark-cli), python3. Fedora: sudo dnf install tcpdump wireshark-cli

set -euo pipefail

# ---------- preflight ----------
if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo $0 $*" >&2; exit 1
fi

missing=()
command -v tcpdump >/dev/null || missing+=(tcpdump)
command -v tshark  >/dev/null || missing+=(wireshark-cli)
command -v python3 >/dev/null || missing+=(python3)
if ((${#missing[@]})); then
  read -rp "Missing: ${missing[*]}. Install with dnf now? [Y/n] " a
  [[ ${a:-Y} =~ ^[Yy]$ ]] || exit 1
  dnf install -y "${missing[@]}"
fi

# ---------- pick interface ----------
IFACE="${1:-}"
if [[ -z $IFACE ]]; then
  # Guess: an interface holding 192.168.0.1/24, or NetworkManager "shared" (10.42.x.1)
  IFACE=$(ip -o -4 addr show | awk '$4 ~ /^192\.168\.0\.1\// || $4 ~ /^10\.42\./ {print $2; exit}')
  echo "Interfaces:"
  ip -br -4 addr show | grep -v '^lo ' | sed 's/^/  /'
  read -rp "LAN-side interface (the USB adapter feeding the AP) [${IFACE:-none detected}]: " ans
  IFACE="${ans:-$IFACE}"
fi
ip link show "$IFACE" >/dev/null 2>&1 || { echo "No such interface: $IFACE" >&2; exit 1; }

# ---------- pick the Wii U ----------
TARGET="${2:-}"
if [[ -z $TARGET ]]; then
  echo
  echo "Devices seen on $IFACE (Wii U MAC: System Settings > Internet > View MAC Address):"
  ip -4 neigh show dev "$IFACE" | awk '{printf "  %-16s %s %s\n",$1,$3,$NF}'
  for f in /var/lib/NetworkManager/dnsmasq-"$IFACE".leases /var/lib/dnsmasq/*.leases /var/lib/dhcpd/dhcpd.leases; do
    [[ -r $f ]] && { echo "  DHCP leases ($f):"; awk '{printf "    %-16s %s %s\n",$3,$2,$4}' "$f" 2>/dev/null; }
  done
  read -rp "Wii U IP or MAC: " TARGET
fi
if [[ $TARGET =~ ^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$ ]]; then
  MAC=$(tr 'A-F-' 'a-f:' <<<"$TARGET")
  WIIU_IP=$(ip -4 neigh show dev "$IFACE" | awk -v m="$MAC" 'tolower($3)==m {print $1; exit}')
  [[ -n $WIIU_IP ]] || { echo "MAC $MAC not in neighbour table yet — turn the Wii U on / open the Wii U Menu, then retry." >&2; exit 1; }
else
  WIIU_IP="$TARGET"
fi

# ---------- output ----------
REAL_USER="${SUDO_USER:-root}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
OUT="$REAL_HOME/wiiu-capture-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
PCAP="$OUT/wiiu.pcap"
REPORT="$OUT/report.txt"

echo
echo "Interface: $IFACE   Wii U: $WIIU_IP   Output: $OUT"
echo "Capturing ALL traffic to/from the Wii U. Reproduce the error now, then press Ctrl-C."
echo "Live view shows DNS, TCP connect/reset, TLS handshake messages and alerts:"
echo "--------------------------------------------------------------------------------"

# Full capture to file (-U = flush per packet so nothing is lost on Ctrl-C)
tcpdump -i "$IFACE" -s 0 -U -w "$PCAP" host "$WIIU_IP" 2>/dev/null &
DUMP_PID=$!

# Live, filtered view
tshark -i "$IFACE" -f "host $WIIU_IP" -l -n \
  -Y 'dns || tls.handshake || tls.alert_message || tcp.flags.syn==1 || tcp.flags.reset==1 || (tcp.flags.fin==1 && tcp.port==443)' \
  -T fields -E separator=$'\t' \
  -e frame.time_relative -e ip.src -e ip.dst -e tcp.dstport -e _ws.col.info 2>/dev/null \
  | awk -F'\t' '{printf "%8.3fs  %-15s -> %-15s %-5s %s\n",$1,$2,$3,$4,$5; fflush()}' &
LIVE_PID=$!

stop() { kill "$DUMP_PID" "$LIVE_PID" 2>/dev/null || true; wait 2>/dev/null || true; }
trap stop INT TERM
wait "$DUMP_PID" 2>/dev/null || true
trap - INT TERM
stop
echo
echo "--------------------------------------------------------------------------------"
echo "Capture stopped. Analysing..."

# ---------- analysis ----------
tshark -r "$PCAP" -n -T fields -E separator='|' -E occurrence=a -E aggregator=',' \
  -e frame.number -e frame.time_relative -e ip.src -e ip.dst \
  -e tcp.stream -e tcp.srcport -e tcp.dstport \
  -e tcp.flags.syn -e tcp.flags.ack -e tcp.flags.reset -e tcp.flags.fin -e tcp.len \
  -e tls.record.content_type -e tls.record.version -e tls.handshake.type \
  -e tls.handshake.extensions_server_name -e tls.alert_message.level -e tls.alert_message.desc \
  -e dns.flags.response -e dns.qry.name -e dns.a -e dns.flags.rcode \
  >"$OUT/fields.txt" 2>/dev/null || true

WIIU_IP="$WIIU_IP" python3 -I - "$OUT/fields.txt" >"$REPORT" <<'PYEOF'
import os, sys, collections
wiiu = os.environ["WIIU_IP"]
raw = open(sys.argv[1]).read()

HS = {1:"ClientHello",2:"ServerHello",4:"NewSessionTicket",8:"EncryptedExtensions",11:"Certificate",
      12:"ServerKeyExchange",13:"CertificateRequest",14:"ServerHelloDone",15:"CertificateVerify",
      16:"ClientKeyExchange",20:"Finished"}
ALERT = {0:"close_notify",10:"unexpected_message",20:"bad_record_mac",40:"handshake_failure",
         42:"bad_certificate",43:"unsupported_certificate",44:"certificate_revoked",45:"certificate_expired",
         46:"certificate_unknown",47:"illegal_parameter",48:"unknown_ca",49:"access_denied",50:"decode_error",
         51:"decrypt_error",70:"protocol_version",71:"insufficient_security",80:"internal_error",
         86:"inappropriate_fallback",90:"user_canceled",112:"unrecognized_name",116:"certificate_required"}
VER = {"0x0300":"SSL3","0x0301":"TLS1.0","0x0302":"TLS1.1","0x0303":"TLS1.2","0x0304":"TLS1.3"}

def ints(s): return [int(x,0) for x in s.split(",") if x.strip()] if s else []

dns, streams = [], collections.OrderedDict()
for line in raw.splitlines():
    f = line.split("|")
    if len(f) < 22: continue
    (num,t,src,dst,stream,sp,dp,syn,ack,rst,fin,tlen,ctype,rver,hst,sni,alvl,adesc,dresp,qname,da,rcode) = f[:22]
    if qname:
        if dresp == "1" or dresp.lower() == "true":
            dns.append(f"{float(t):8.3f}s  {qname:40s} -> {da or '(no A record, rcode '+rcode+')'}")
        continue
    if not stream: continue
    s = streams.setdefault(stream, {"server": dst if src == wiiu else src, "port": dp if src == wiiu else sp,
                                     "sni": "", "ev": [], "flags": set(), "ver": set()})
    who = "WiiU " if src == wiiu else "SERVER"
    tb = lambda x: x in ("1","True","true")
    if sni: s["sni"] = sni.split(",")[0]
    for v in rver.split(","):
        if v: s["ver"].add(VER.get(v, v))
    ev = []
    if tb(syn) and not tb(ack): ev.append("SYN"); s["flags"].add("syn")
    if tb(syn) and tb(ack): ev.append("SYN-ACK"); s["flags"].add("synack")
    if tb(rst): ev.append("RST"); s["flags"].add(f"rst_{who.strip()}")
    if tb(fin): ev.append("FIN"); s["flags"].add(f"fin_{who.strip()}")
    for h in ints(hst):
        n = HS.get(h, f"hs{h}"); ev.append(n); s["flags"].add(f"{n}_{who.strip()}")
    for d in ints(adesc):
        n = ALERT.get(d, f"alert{d}"); ev.append(f"ALERT:{n}"); s["flags"].add(f"alert_{who.strip()}")
        s.setdefault("alerts", []).append(f"{who.strip()} {n}")
    if "23" in ctype.split(","): ev.append("AppData"); s["flags"].add(f"appdata_{who.strip()}")
    if ev:
        s["ev"].append(f"{float(t):8.3f}s  {who} {' '.join(ev)}")

def verdict(s):
    F = s["flags"]
    if "syn" in F and "synack" not in F:
        return "NO ANSWER: server never accepted the TCP connection (unreachable / blocked)."
    if "synack" in F and "ClientHello_WiiU" not in F:
        return ("CONSOLE ABORTED BEFORE TLS: TCP connected, but the Wii U closed it without sending a "
                "ClientHello -> local SSL setup failed (client cert / SSL module problem on the console).")
    if "ClientHello_WiiU" in F and "ServerHello_SERVER" not in F:
        if "alert_SERVER" in F or "rst_SERVER" in F:
            return "SERVER REJECTED ClientHello (protocol version / cipher mismatch) -> server-side."
        return "NO ServerHello: server went silent after ClientHello (server-side or path issue)."
    if "ServerHello_SERVER" in F and "Finished_WiiU" not in F and "ClientKeyExchange_WiiU" not in F:
        cr = " Server REQUESTED a client certificate." if "CertificateRequest_SERVER" in F else ""
        if "alert_WiiU" in F or "rst_WiiU" in F or "fin_WiiU" in F:
            return ("CONSOLE REJECTED SERVER: Wii U aborted after ServerHello/Certificate -> console-side "
                    "verification/cert problem." + cr)
        return "STALLED after ServerHello." + cr
    if "CertificateRequest_SERVER" in F and "Certificate_WiiU" not in F:
        return "Server asked for a client cert and the Wii U did NOT send one -> console client cert missing/broken."
    if "alert_SERVER" in F:
        return "SERVER ALERT after handshake progressed -> server rejected something (see alerts; client cert?)."
    if "appdata_WiiU" in F and "appdata_SERVER" in F:
        return "TLS OK: handshake completed and encrypted data flowed both ways."
    return "Inconclusive — read the timeline."

print("Wii U TLS capture report")
print("========================")
print(f"Wii U: {wiiu}")
print()
print("DNS answers")
print("-----------")
print("\n".join(dns) if dns else "(none captured — console may have cached them; reboot Wii U and re-run for a full picture)")
print()
print("Connections")
print("-----------")
if not streams: print("(no TCP connections captured)")
for sid, s in streams.items():
    print(f"[stream {sid}] {s['server']}:{s['port']}  SNI={s['sni'] or '-'}  TLS={','.join(sorted(s['ver'])) or '-'}")
    for e in s["ev"]: print("   " + e)
    if s.get("alerts"): print("   alerts: " + "; ".join(s["alerts"]))
    print("   VERDICT: " + verdict(s))
    print()
print("Key: ClientHello=Wii U starts TLS; ServerHello/Certificate=server answers; CertificateRequest=server")
print("wants the console's client cert; ALERT=who gave up and why; RST/FIN=who hung up.")
PYEOF

chown -R "$REAL_USER": "$OUT"
cat "$REPORT"
echo
echo "Saved: $REPORT  and  $PCAP  (open the pcap in Wireshark for full detail)"
