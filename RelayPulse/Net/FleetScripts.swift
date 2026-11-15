import Foundation

/// Shell scripts for Add boxes, MyFamily and Security. Generated from the
/// Android app's assets/scripts (the same files desktop RelayPulse runs), so
/// all three apps change servers in exactly the same way. Do not edit by hand:
/// edit the Android asset and regenerate.
enum FleetScripts {
    static let boxScan = #"""
export LC_ALL=C
rp_val() { awk -v k="$1" '$1==k && NF>=2 {print $2; exit}' "$2" 2>/dev/null; }
rp_one() {
  [ -r "$2" ] || return 0
  rp_dd=$(rp_val DataDirectory "$2"); [ -n "$rp_dd" ] || rp_dd=$4
  rp_load=$(systemctl show -p LoadState "$3" 2>/dev/null | sed "s/^LoadState=//")
  rp_act=$(systemctl is-active "$3" 2>/dev/null)
  rp_en=$(systemctl is-enabled "$3" 2>/dev/null)
  rp_fp=$(awk '{print $NF; exit}' "$rp_dd/fingerprint" 2>/dev/null)
  rp_or=$(awk '$1=="ORPort" && NF>=2 && $2 !~ /^\[/ {print $2; exit}' "$2" 2>/dev/null)
  printf "RPRELAY|%s|%s|%s|%s|%s|%s|%s|%s\n" "$1" "$(rp_val Nickname "$2")" "$(rp_val Address "$2")" "$rp_or" "$rp_load" "$rp_act" "$rp_en" "$rp_fp"
}
[ -f /etc/anon/anonrc ] && rp_one "" /etc/anon/anonrc anon@default /var/lib/anon
for f in /etc/anon/anonrc-*; do
  [ -f "$f" ] || continue
  n=${f##*-}
  case "$n" in ""|*[!0-9]*) continue ;; esac
  rp_one "$n" "$f" "anon$n" "/var/lib/anon-$n"
done
for d in /etc/anon/instances/*/; do
  [ -d "$d" ] || continue
  n=$(basename "$d")
  rp_one "$n" "${d}anonrc" "anon@$n" "/var/lib/anon-instances/$n"
done
printf "RPAGENT|%s\n" "$(systemctl is-active anyone-agent 2>/dev/null)"
printf "RPDONE\n"

"""#

    static let auditBody = #"""
ANONRC=""
LOCAL_IP=$(echo $SSH_CONNECTION | awk '{print $3}')
# Sunucu kaydinda instance adi varsa once onu kullan (ayni IP'de iki relay)
AI_NUM=""
case "$ANON_INSTANCE" in
  anon[0-9]|anon[0-9][0-9]) AI_NUM=${ANON_INSTANCE#anon} ;;
  [0-9]|[0-9][0-9]) AI_NUM=$ANON_INSTANCE ;;
esac
if [ -n "$AI_NUM" ] && [ -f "/etc/anon/anonrc-$AI_NUM" ]; then
  ANONRC="/etc/anon/anonrc-$AI_NUM"
elif [ -n "$ANON_INSTANCE" ] && [ -f "/etc/anon/instances/$ANON_INSTANCE/anonrc" ]; then
  ANONRC="/etc/anon/instances/$ANON_INSTANCE/anonrc"
fi
# Try IP-matched anonrc first (multi-instance servers)
if [ -z "$ANONRC" ] && [ -n "$LOCAL_IP" ]; then
  for rc in /etc/anon/anonrc-* /etc/anon/instances/*/anonrc; do
    [ -f "$rc" ] || continue
    if grep -q "^Address $LOCAL_IP" "$rc" 2>/dev/null; then
      ANONRC="$rc"
      break
    fi
  done
fi
# Fallback to default paths
if [ -z "$ANONRC" ]; then
  for p in /etc/anon/anonrc /usr/local/etc/anon/anonrc /etc/tor/torrc; do
    [ -f "$p" ] && ANONRC="$p" && break
  done
fi
echo "ANONRC=$ANONRC"
if [ -n "$ANONRC" ]; then
  awk '/^(ContactInfo|MyFamily|Nickname)/ {print}' "$ANONRC" 2>/dev/null || true
fi
# Find fingerprint in DataDirectory matching the anonrc
FP_FILE=""
if [ -n "$ANONRC" ]; then
  DATADIR=$(grep '^DataDirectory' "$ANONRC" 2>/dev/null | awk '{print $2}' | head -1)
  [ -n "$DATADIR" ] && [ -f "$DATADIR/fingerprint" ] && FP_FILE="$DATADIR/fingerprint"
fi
[ -z "$FP_FILE" ] && [ -f /var/lib/anon/fingerprint ] && FP_FILE=/var/lib/anon/fingerprint
[ -z "$FP_FILE" ] && [ -f /var/lib/tor/fingerprint ] && FP_FILE=/var/lib/tor/fingerprint
if [ -n "$FP_FILE" ]; then
  awk 'NR==1 { for (i=1; i<=NF; i++) { fp=$i; sub(/^\$/, "", fp); if (fp ~ /^[A-Fa-f0-9]{40}$/) { print "FINGERPRINT=" fp; exit } } }' "$FP_FILE"
fi
if command -v anon >/dev/null 2>&1; then
  echo "ANON_VERSION=$(anon --version 2>/dev/null | head -1)"
elif [ -x /usr/bin/anon ]; then
  echo "ANON_VERSION=$(/usr/bin/anon --version 2>/dev/null | head -1)"
fi
MULTI_SVCS2=$(systemctl list-units --state=active,activating,failed --no-legend --plain 'anon@*' 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
NAMED_SVCS2=$(systemctl list-units --state=active,activating,failed --no-legend --plain 'anon[0-9]*.service' 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
if [ -n "$AI_NUM" ] && [ -f "/etc/anon/anonrc-$AI_NUM" ]; then
  MULTI_SVCS2="anon$AI_NUM.service"; NAMED_SVCS2=""
elif [ -n "$ANON_INSTANCE" ] && [ -f "/etc/anon/instances/$ANON_INSTANCE/anonrc" ]; then
  MULTI_SVCS2="anon@$ANON_INSTANCE.service"; NAMED_SVCS2=""
fi
for svc in $MULTI_SVCS2 $NAMED_SVCS2 anon.service anon anon@default anyone anyone-relay tor-anon; do
  case "$(systemctl show -p LoadState --value "$svc" 2>/dev/null)" in ''|not-found|masked) continue;; esac
  s=$(systemctl is-active "$svc" 2>/dev/null || true)
  [ -n "$s" ] && echo "SERVICE=$svc:$s" && break
done

"""#

    static let pickAnonrc = #"""
ANONRC=""
ANON_UNIT=""
LOCAL_IP=$(echo $SSH_CONNECTION | awk '{print $3}')
AI_NUM=""
case "$ANON_INSTANCE" in
  anon[0-9]|anon[0-9][0-9]) AI_NUM=${ANON_INSTANCE#anon} ;;
  [0-9]|[0-9][0-9]) AI_NUM=$ANON_INSTANCE ;;
esac
if [ -n "$AI_NUM" ] && [ -f "/etc/anon/anonrc-$AI_NUM" ]; then
  ANONRC="/etc/anon/anonrc-$AI_NUM"; ANON_UNIT="anon$AI_NUM.service"
elif [ -n "$ANON_INSTANCE" ] && [ -f "/etc/anon/instances/$ANON_INSTANCE/anonrc" ]; then
  ANONRC="/etc/anon/instances/$ANON_INSTANCE/anonrc"; ANON_UNIT="anon@$ANON_INSTANCE.service"
fi
if [ -z "$ANONRC" ] && [ -n "$LOCAL_IP" ]; then
  for rc in /etc/anon/anonrc-* /etc/anon/instances/*/anonrc; do
    [ -f "$rc" ] || continue
    grep -q "^Address $LOCAL_IP" "$rc" 2>/dev/null && ANONRC="$rc" && break
  done
fi
if [ -z "$ANONRC" ]; then
  for p in /etc/anon/anonrc /usr/local/etc/anon/anonrc /etc/tor/torrc; do
    [ -f "$p" ] && ANONRC="$p" && break
  done
fi
# An Address match picks the config but not its unit, and the reload then
# went to the first anon unit on the box: the second relay's anonrc-2 was
# written while the first relay's anon1 was reloaded, so the second relay
# never took the new family.
if [ -n "$ANONRC" ] && [ -z "$ANON_UNIT" ]; then
  case "$ANONRC" in
    /etc/anon/anonrc) ANON_UNIT="anon@default.service" ;;
    /etc/anon/anonrc-*) ANON_UNIT="anon${ANONRC##*-}.service" ;;
    /etc/anon/instances/*/anonrc) ANON_UNIT=${ANONRC#/etc/anon/instances/}; ANON_UNIT="anon@${ANON_UNIT%/anonrc}.service" ;;
  esac
  case "$(systemctl show -p LoadState --value "$ANON_UNIT" 2>/dev/null)" in ''|not-found|masked) ANON_UNIT="" ;; esac
fi

"""#

    static let readAnonrcBody = #"""
(set -e
@@PICK_ANONRC@@if [ -z "$ANONRC" ]; then
  for p in /etc/anon/anonrc /usr/local/etc/anon/anonrc /etc/tor/torrc; do
    [ -f "$p" ] && ANONRC="$p" && break
  done
fi
if [ -z "$ANONRC" ]; then
  echo 'anonrc not found' >&2
  exit 1
fi
printf '===ANONRC_PATH===\n%s\n' "$ANONRC"
printf '===ANONRC_BEGIN===\n'
cat "$ANONRC"
printf '\n===ANONRC_END===\n')

"""#

    static let writeHead = #"""
(set -e
@@PICK_ANONRC@@if [ -z "$ANONRC" ]; then
  for p in /etc/anon/anonrc /usr/local/etc/anon/anonrc /etc/tor/torrc; do
    [ -f "$p" ] && ANONRC="$p" && break
  done
fi
if [ -z "$ANONRC" ]; then
  echo 'anonrc not found' >&2
  exit 1
fi
cp -a "$ANONRC" "$ANONRC.bak"
cp -a "$ANONRC" "$ANONRC.bak-$(date +%Y%m%d-%H%M%S)"
printf %s '@@B64@@' | base64 -d > "$ANONRC.new"
mv "$ANONRC.new" "$ANONRC"
chown --reference "$ANONRC.bak" "$ANONRC" 2>/dev/null || true
chmod --reference "$ANONRC.bak" "$ANONRC" 2>/dev/null || true
VERIFY=skipped

"""#

    static let writeVerify = #"""
if command -v anon >/dev/null 2>&1; then
  # Verify as the user that owns the DataDirectory. Run as root against a data
  # dir owned by debian-anon, anon warns "not owned by this user" and then
  # aborts (exit 134, munmap_chunk) - a valid config read as broken, the .bak
  # restored, and the write lost.
  RC_DD=$(awk '/^DataDirectory/{print $2; exit}' "$ANONRC")
  RC_OWNER=$([ -n "$RC_DD" ] && stat -c %U "$RC_DD" 2>/dev/null || echo root)
  AS_OWNER=""
  if [ -n "$RC_OWNER" ] && [ "$RC_OWNER" != root ] && command -v runuser >/dev/null 2>&1; then AS_OWNER="runuser -u $RC_OWNER --"; fi
  if ! $AS_OWNER anon -f "$ANONRC" --verify-config >/tmp/anyone-anonrc-verify.log 2>&1; then
    if grep -qiE 'User has not agreed to the terms|Not agreed to terms|/root/\.anon/anons\.tmp|No such file or directory' /tmp/anyone-anonrc-verify.log 2>/dev/null; then
      VERIFY=skipped_terms
    else
      echo "VERIFY_FAILED"
      cat /tmp/anyone-anonrc-verify.log
      # roll back only on real config failures
      mv "$ANONRC.bak" "$ANONRC"
      exit 2
    fi
  else
    VERIFY=ok
  fi
fi

"""#

    static let writeReload = #"""
MULTI_SVCS4=$(systemctl list-units --state=active,activating,failed --no-legend --plain 'anon@*' 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
NAMED_SVCS4=$(systemctl list-units --state=active,activating,failed --no-legend --plain 'anon[0-9]*.service' 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
SVC_LIST="$ANON_UNIT"
[ -n "$SVC_LIST" ] || SVC_LIST="$MULTI_SVCS4 $NAMED_SVCS4 anon.service anon anon@default anyone anyone-relay tor-anon"
for svc in $SVC_LIST; do
  if systemctl status "$svc" >/dev/null 2>&1; then
    # Reload (HUP), never restart: a restart resets the relay's uptime multiplier.
    PID_BEFORE=$(systemctl show -p MainPID --value "$svc" 2>/dev/null)
    systemctl reload "$svc" 2>/dev/null || systemctl kill --kill-whom=main -s HUP "$svc"
    RESTARTED="$svc"
    break
  fi
done
sleep 2
ACTIVE=unknown
if [ "$RESTARTED" != none ]; then
  ACTIVE=$(systemctl is-active "$RESTARTED" 2>/dev/null || echo unknown)
  echo "PID_BEFORE=$PID_BEFORE"
  echo "PID_AFTER=$(systemctl show -p MainPID --value "$RESTARTED" 2>/dev/null)"
fi
echo "ACTIVE=$ACTIVE"

"""#

    static let writeTail = #"""
echo "ANONRC=$ANONRC"
echo "VERIFY=$VERIFY"
echo "RESTARTED=$RESTARTED")

"""#

    static let secProbe = #"""
echo "F2B=$(systemctl is-active fail2ban 2>/dev/null)"
echo "BAN=$(fail2ban-client status sshd 2>/dev/null | awk '/Total banned/{print $NF}')"
echo "PW=$(sshd -T 2>/dev/null | awk '/^passwordauthentication/{print $2}')"
echo "MS=$(sshd -T 2>/dev/null | awk '/^maxstartups/{print $2}')"
echo "PORT=$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | head -1)"


"""#

    static let hardenSshHead = #"""
set -e
F=/etc/ssh/sshd_config.d/99-hardening.conf
mkdir -p /etc/ssh/sshd_config.d
B=$(mktemp); [ -f "$F" ] && cp -p "$F" "$B" || : > "$B"
touch "$F"

"""#

    static let hardenSshLimits = #"""
sed -i -E '/^[[:space:]]*(MaxStartups|LoginGraceTime)[[:space:]]/Id' "$F"
printf '%s\n' 'MaxStartups 10:30:60' 'LoginGraceTime 20' >> "$F"
echo STEP_LIMITS_OK

"""#

    static let hardenSshPassword = #"""
sed -i -E '/^[[:space:]]*#?[[:space:]]*PasswordAuthentication/Id' "$F"
printf '%s\n' 'PasswordAuthentication no' >> "$F"
CI=/etc/ssh/sshd_config.d/50-cloud-init.conf
if grep -qiE '^[[:space:]]*PasswordAuthentication' "$CI" 2>/dev/null; then cp -p "$CI" "$B.ci"; sed -i 's/^[[:space:]]*PasswordAuthentication/#&/I' "$CI"; fi
echo STEP_PASSWORD_OK

"""#

    static let hardenSshTail = #"""
if ! sshd -t 2>/tmp/rp-sshd-t.txt; then cp -p "$B" "$F"; [ -f "$B.ci" ] && cp -p "$B.ci" /etc/ssh/sshd_config.d/50-cloud-init.conf; echo "SSHD_TEST_FAILED $(head -c 300 /tmp/rp-sshd-t.txt)"; exit 1; fi
systemctl reload ssh 2>/dev/null || systemctl reload sshd
rm -f "$B" "$B.ci"

"""#

    static let hardenFail2ban = #"""
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null 2>&1 || true
apt-get install -y -qq fail2ban >/dev/null 2>&1 || true
command -v fail2ban-server >/dev/null 2>&1 || { echo FAIL2BAN_INSTALL_FAILED; exit 1; }
[ -f /etc/fail2ban/jail.local ] && cp -p /etc/fail2ban/jail.local /etc/fail2ban/jail.local.relaypulse-bak 2>/dev/null || true
cat > /etc/fail2ban/jail.local <<'JAIL'
[sshd]
enabled  = true
port     = ssh
backend  = systemd
maxretry = 4
findtime = 600
bantime  = 3600
ignoreip = 127.0.0.1/8 ::1
JAIL
systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban || true
echo STEP_FAIL2BAN_OK

"""#

    static let agentInstallBody = #"""
set -e
mkdir -p /opt/anyone-agent
echo '@@B64@@' | base64 -d > /opt/anyone-agent/agent.py
chmod +x /opt/anyone-agent/agent.py
# A box has one agent and one token, whichever of its rows asked for the install.
# A token already on the box stays; remove + install is what gets a new one.
RP_TOKEN=$(sed -n 's/^Environment=AGENT_TOKEN=\([A-Za-z0-9]\{20,\}\)$/\1/p' /etc/systemd/system/anyone-agent.service 2>/dev/null | head -1)
[ -n "$RP_TOKEN" ] || RP_TOKEN=@@TOKEN@@
if ! command -v openssl >/dev/null 2>&1; then echo "openssl is not installed"; exit 3; fi
if [ ! -s /opt/anyone-agent/cert.pem ] || [ ! -s /opt/anyone-agent/key.pem ]; then
  openssl req -x509 -newkey rsa:2048 -keyout /opt/anyone-agent/key.pem -out /opt/anyone-agent/cert.pem -sha256 -days 3650 -nodes -subj "/CN=anyone-agent" >/dev/null 2>&1
fi
cat > /etc/systemd/system/anyone-agent.service << SVCEOF
[Unit]
Description=RelayPulse Agent
After=network.target
[Service]
Type=simple
Restart=always
RestartSec=5
Environment=AGENT_TOKEN=$RP_TOKEN
Environment=AGENT_PORT=@@PORT@@
Environment=AGENT_SCHEME=@@SCHEME@@
Environment=AGENT_CERT=/opt/anyone-agent/cert.pem
Environment=AGENT_KEY=/opt/anyone-agent/key.pem
ExecStart=/usr/bin/python3 /opt/anyone-agent/agent.py
[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
systemctl enable anyone-agent
systemctl restart anyone-agent
# Open the agent port when ufw guards the box; never fails the install.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then ufw allow @@PORT@@/tcp >/dev/null 2>&1 && echo "ufw: @@PORT@@/tcp allowed" || true; fi
echo "RP_AGENT_TOKEN=$RP_TOKEN"
sleep 2
systemctl is-active anyone-agent

"""#

    /// Reads fingerprint, Nickname and MyFamily lines of this card's relay.
    static func audit(_ s: Server) -> String { s.instancePrefix + auditBody }

    /// Prints ===ANONRC_PATH===, ===ANONRC_BEGIN=== ... ===ANONRC_END===.
    static func readAnonrc(_ s: Server) -> String {
        s.instancePrefix + readAnonrcBody.replacingOccurrences(of: "@@PICK_ANONRC@@", with: pickAnonrc + "\n")
    }

    /// Never replaces a live anonrc with something identity-less (desktop rule).
    static func isPlausibleAnonrc(_ body: String) -> Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20 &&
            body.range(of: #"(?m)^\s*(ORPort|Nickname)\b"#, options: .regularExpression) != nil
    }

    /// Backup, base64 body, verify-config as the data dir's owner with rollback,
    /// then reload (HUP) — never a restart, which resets the uptime multiplier.
    static func writeAnonrc(_ s: Server, content: String) -> String? {
        guard isPlausibleAnonrc(content) else { return nil }
        let b64 = Data(content.utf8).base64EncodedString()
        return s.instancePrefix
            + writeHead.replacingOccurrences(of: "@@PICK_ANONRC@@", with: pickAnonrc + "\n")
                .replacingOccurrences(of: "@@B64@@", with: b64) + "\n"
            + writeVerify + "\n"
            + "RESTARTED=none\n"
            + writeReload + "\n"
            + writeTail + "\n"
    }

    /// Only the picked hardening steps. A failed `sshd -t` puts the old file back.
    static func harden(fail2ban: Bool, limits: Bool, passwordOff: Bool) -> String {
        var out = ""
        if limits || passwordOff {
            out += hardenSshHead + "\n"
            if limits { out += hardenSshLimits + "\n" }
            if passwordOff { out += hardenSshPassword + "\n" }
            out += hardenSshTail + "\n"
        }
        if fail2ban { out += hardenFail2ban + "\n" }
        return out + "echo HARDEN_DONE\n"
    }

    /// Installs agent.py (the desktop's, v3) as a service. A token already on
    /// the box is kept; the script prints the one in use as RP_AGENT_TOKEN=.
    static func agentInstall(token: String, port: Int, scheme: String) -> String? {
        guard token.range(of: "^[A-Za-z0-9]+$", options: .regularExpression) != nil,
              scheme == "https" || scheme == "http" else { return nil }
        return agentInstallBody
            .replacingOccurrences(of: "@@B64@@", with: BoxAgentSource.base64)
            .replacingOccurrences(of: "@@TOKEN@@", with: token)
            .replacingOccurrences(of: "@@PORT@@", with: String(port))
            .replacingOccurrences(of: "@@SCHEME@@", with: scheme)
    }
}

extension Server {
    /// Tells the scripts which relay of the box this card is (ANON_INSTANCE).
    var instancePrefix: String {
        let i = instance.trimmingCharacters(in: .whitespaces)
        guard !i.isEmpty, i.range(of: "^[A-Za-z0-9@._-]{1,64}$", options: .regularExpression) != nil else { return "" }
        return "ANON_INSTANCE='\(i)'\n"
    }
}
