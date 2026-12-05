#!/usr/bin/env bash
# ==============================================================================
# IPQuality | Dual-Stack (IPv4 + IPv6) Diagnostics
# ==============================================================================

set -uo pipefail
shopt -s extglob

if ((BASH_VERSINFO[0] < 4)); then
    printf '[✗] Bash 4.0+ is required (current: %s).\n' "${BASH_VERSION:-unknown}" >&2
    exit 1
fi

export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=en_US.UTF-8 2>/dev/null || export LC_ALL=C
readonly REPORT_TIME=$(date -u +"%Y-%m-%d %H:%M:%S UTC")

# ==============================================================================
# CONFIGURATION & CLI ARGUMENTS
# ==============================================================================
STACK_MODE="dual"
CUSTOM_IP=""
MASK_IP=false
JSON_MODE=false
SKIP_STREAM=false
SKIP_MAIL=false
FORCE_NO_COLOR=false

readonly CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-3}"
readonly CURL_MAX_TIME="${CURL_MAX_TIME:-6}"
readonly UA_BROWSER="Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0"

usage() {
    cat <<'EOF'
Usage: bash ipcheck.sh [OPTIONS]

Options:
  -4, --ipv4         Check IPv4 only
  -6, --ipv6         Check IPv6 only
  -i, --ip <IP>      Check a specific IPv4 or IPv6 address (skips local checks)
  -m, --mask         Mask IP (keep first 2 octets/groups) & hide PTR domain
  -f, --fast         Skip streaming/AI/CDN and Port 25/MX checks
      --no-stream    Skip Streaming, AI & CDN checks
      --no-mail      Skip Port 25 & MX reachability checks
  -j, --json         Output report as JSON
      --no-color     Disable ANSI colors
  -h, --help         Show this help message
EOF
}

while (($# > 0)); do
    case "$1" in
        -4|--ipv4)      STACK_MODE="4"; shift ;;
        -6|--ipv6)      STACK_MODE="6"; shift ;;
        -i|--ip)
            if (($# < 2)) || [[ -z "${2:-}" ]]; then
                printf '[✗] Option %s requires an IP address.\n' "$1" >&2
                exit 1
            fi
            CUSTOM_IP="$2"
            shift 2
            ;;
        --ip=*)
            CUSTOM_IP="${1#*=}"
            if [[ -z "$CUSTOM_IP" ]]; then
                printf '[✗] Option --ip= requires an IP address.\n' >&2
                exit 1
            fi
            shift
            ;;
        -m|--mask)      MASK_IP=true; shift ;;
        -f|--fast)      SKIP_STREAM=true; SKIP_MAIL=true; shift ;;
        --no-stream)    SKIP_STREAM=true; shift ;;
        --no-mail)      SKIP_MAIL=true; shift ;;
        -j|--json)      JSON_MODE=true; shift ;;
        --no-color)     FORCE_NO_COLOR=true; shift ;;
        -h|--help)      usage; exit 0 ;;
        *)
            printf '[✗] Unknown option: %s (use -h for help)\n' "$1" >&2
            exit 1
            ;;
    esac
done

# ==============================================================================
# COLORS, CONSTANTS & CLEANUP
# ==============================================================================
if [[ -t 1 && -z "${NO_COLOR:-}" && "$FORCE_NO_COLOR" == false && "$JSON_MODE" == false ]]; then
    readonly C_RESET=$'\033[0m'
    readonly C_BOLD=$'\033[1m'
    readonly C_DIM=$'\033[0;90m'
    readonly C_CYAN=$'\033[1;36m'
    readonly C_BAR=$'\033[0;36m'
    readonly C_GREEN=$'\033[1;32m'
    readonly C_YELLOW=$'\033[1;33m'
    readonly C_RED=$'\033[1;31m'
    readonly C_BLUE=$'\033[1;34m'
    readonly C_BADGE=$'\033[1;30;46m'
else
    readonly C_RESET="" C_BOLD="" C_DIM="" C_CYAN="" C_BAR=""
    readonly C_GREEN="" C_YELLOW="" C_RED="" C_BLUE="" C_BADGE=""
fi

readonly CLEAR_LINE=$'\r\033[K'
readonly SPINNER_FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
readonly BOX_TOP="╭────────────────────────────────────────────────────────────────────────────╮"
readonly BOX_BOT="╰────────────────────────────────────────────────────────────────────────────╯"

# DNSBL lists (active IPv4 lists & IPv6-capable lists)
readonly -a RBL_LIST_V4=(
    "zen.spamhaus.org"
    "b.barracudacentral.org"
    "bl.spamcop.net"
    "dnsbl-1.uceprotect.net"
    "psbl.surriel.com"
    "db.wpbl.info"
    "ix.dnsbl.manitu.net"
    "0spam.fusionzero.com"
    "rbl.interserver.net"
    "dnsbl.dronebl.org"
)
readonly -a RBL_LIST_V6=(
    "zen.spamhaus.org"
    "dnsbl.dronebl.org"
    "all.s5h.net"
    "bl.mailspike.net"
    "ix.dnsbl.manitu.net"
)

readonly -a MAIL_PROVIDERS=(
    "Gmail|gmail-smtp-in.l.google.com"
    "Outlook|outlook-com.olc.protection.outlook.com"
    "Yahoo|mta5.am0.yahoodns.net"
    "Apple|mx01.mail.icloud.com"
    "Proton|mail.protonmail.ch"
    "Yandex|mx.yandex.ru"
    "Mail.ru|mxs.mail.ru"
    "Zoho|mx.zoho.com"
)

BASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ipq.XXXXXX")
FRAME_IDX=0

cleanup() {
    trap - EXIT INT TERM
    [[ -t 2 ]] && printf '%s' "$CLEAR_LINE" >&2
    local pid
    for pid in $(jobs -pr 2>/dev/null); do
        if command -v pkill &>/dev/null; then
            pkill -TERM -P "$pid" 2>/dev/null || true
        fi
        kill -TERM "$pid" 2>/dev/null || true
    done
    [[ -n "${BASE_TMP:-}" && -d "$BASE_TMP" ]] && rm -rf -- "$BASE_TMP"
}
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap cleanup EXIT

# ==============================================================================
# DEPENDENCIES
# ==============================================================================
check_deps() {
    local missing_cmds=()
    local need_dns=false
    local cmd

    for cmd in curl jq awk sed grep tr head cut wc timeout; do
        command -v "$cmd" &>/dev/null || missing_cmds+=("$cmd")
    done
    if ! command -v dig &>/dev/null && ! command -v host &>/dev/null; then
        need_dns=true
    fi

    ((${#missing_cmds[@]} == 0)) && [[ "$need_dns" == false ]] && return 0

    if ((${EUID:-$(id -u)} == 0)); then
        local pm="" pkgs=() c
        if command -v apt-get &>/dev/null; then
            for c in "${missing_cmds[@]}"; do
                case "$c" in
                    awk) pkgs+=("gawk") ;;
                    timeout|tr|head|cut|wc) pkgs+=("coreutils") ;;
                    *) pkgs+=("$c") ;;
                esac
            done
            [[ "$need_dns" == true ]] && pkgs+=("dnsutils")
            apt-get update -qq && apt-get install -y -qq "${pkgs[@]}" &>/dev/null || true
        elif command -v dnf &>/dev/null || command -v yum &>/dev/null; then
            pm=$(command -v dnf &>/dev/null && echo "dnf" || echo "yum")
            for c in "${missing_cmds[@]}"; do
                case "$c" in
                    awk) pkgs+=("gawk") ;;
                    timeout|tr|head|cut|wc) pkgs+=("coreutils") ;;
                    *) pkgs+=("$c") ;;
                esac
            done
            [[ "$need_dns" == true ]] && pkgs+=("bind-utils")
            "$pm" install -y -q "${pkgs[@]}" &>/dev/null || true
        elif command -v apk &>/dev/null; then
            for c in "${missing_cmds[@]}"; do
                case "$c" in
                    awk) pkgs+=("gawk") ;;
                    timeout|tr|head|cut|wc) pkgs+=("coreutils") ;;
                    *) pkgs+=("$c") ;;
                esac
            done
            [[ "$need_dns" == true ]] && pkgs+=("bind-tools")
            apk add --no-cache "${pkgs[@]}" &>/dev/null || true
        elif command -v pacman &>/dev/null; then
            for c in "${missing_cmds[@]}"; do
                case "$c" in
                    awk) pkgs+=("gawk") ;;
                    timeout|tr|head|cut|wc) pkgs+=("coreutils") ;;
                    *) pkgs+=("$c") ;;
                esac
            done
            [[ "$need_dns" == true ]] && pkgs+=("bind")
            pacman -Sy --noconfirm --needed "${pkgs[@]}" &>/dev/null || true
        elif command -v zypper &>/dev/null; then
            for c in "${missing_cmds[@]}"; do
                case "$c" in
                    awk) pkgs+=("gawk") ;;
                    timeout|tr|head|cut|wc) pkgs+=("coreutils") ;;
                    *) pkgs+=("$c") ;;
                esac
            done
            [[ "$need_dns" == true ]] && pkgs+=("bind-utils")
            zypper --non-interactive install "${pkgs[@]}" &>/dev/null || true
        fi
    fi

    local still_missing=()
    for cmd in curl jq awk sed grep tr head cut wc timeout; do
        command -v "$cmd" &>/dev/null || still_missing+=("$cmd")
    done
    if ! command -v dig &>/dev/null && ! command -v host &>/dev/null; then
        still_missing+=("dig/host")
    fi

    if ((${#still_missing[@]} > 0)); then
        printf '%s[✗]%s Missing dependencies: %s. Install manually or run as root.\n' \
            "$C_RED" "$C_RESET" "${still_missing[*]}" >&2
        exit 1
    fi
}

# ==============================================================================
# IP, PRIVACY MASKING, NETWORK & UTILITY HELPERS
# ==============================================================================
is_uint() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

pick_first() {
    local v
    for v in "$@"; do
        if [[ -n "$v" && "$v" != "N/A" && "$v" != "null" ]]; then
            printf '%s' "$v"
            return 0
        fi
    done
    printf 'N/A'
}

is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local o1 o2 o3 o4 oct
    IFS='.' read -r o1 o2 o3 o4 <<<"$ip"
    for oct in "$o1" "$o2" "$o3" "$o4"; do
        [[ "$oct" =~ ^0[0-9]+$ ]] && return 1
        ((10#$oct <= 255)) || return 1
    done
    return 0
}

expand_ipv6() {
    local ip="$1"
    awk -v ip="$ip" 'BEGIN {
        if (ip ~ /[^0-9a-fA-F:]/ || ip !~ /:/) exit 1
        if (ip ~ /::.*::/ || ip ~ /:::/) exit 1
        if (index(ip, "::") > 0) {
            pos = index(ip, "::")
            left = substr(ip, 1, pos - 1)
            right = substr(ip, pos + 2)
            nl = (left == "" ? 0 : split(left, L, ":"))
            nr = (right == "" ? 0 : split(right, R, ":"))
            if (nl + nr >= 8) exit 1
            n = 0
            for (i = 1; i <= nl; i++) G[++n] = L[i]
            for (i = 1; i <= 8 - nl - nr; i++) G[++n] = "0"
            for (i = 1; i <= nr; i++) G[++n] = R[i]
        } else {
            n = split(ip, G, ":")
            if (n != 8) exit 1
        }
        out = ""
        for (i = 1; i <= 8; i++) {
            if (length(G[i]) < 1 || length(G[i]) > 4 || G[i] ~ /[^0-9a-fA-F]/) exit 1
            g = tolower(G[i])
            while (length(g) < 4) g = "0" g
            out = out g
        }
        print out
    }'
}

is_valid_ipv6() {
    expand_ipv6 "$1" >/dev/null 2>&1
}

reverse_ip_for_rbl() {
    local ip="$1"
    if [[ "$ip" == *":"* ]]; then
        local expanded
        expanded=$(expand_ipv6 "$ip") || return 1
        awk -v h="$expanded" 'BEGIN {
            out = ""
            for (i = length(h); i >= 1; i--) {
                out = out (out == "" ? "" : ".") substr(h, i, 1)
            }
            print out
        }'
    else
        awk -F'.' '{print $4 "." $3 "." $2 "." $1}' <<<"$ip"
    fi
}

mask_ip_addr() {
    local ip="$1"
    if [[ "$ip" == *":"* ]]; then
        local p1 p2
        IFS=':' read -r p1 p2 _ <<<"$ip"
        if [[ -n "$p1" && -n "$p2" ]]; then
            printf '%s:%s::*' "$p1" "$p2"
        elif [[ -n "$p1" ]]; then
            printf '%s::*' "$p1"
        else
            printf '::*'
        fi
    else
        local o1 o2
        IFS='.' read -r o1 o2 _ <<<"$ip"
        printf '%s.%s.*.*' "$o1" "$o2"
    fi
}

mask_ptr_record() {
    local ptr="$1"
    if [[ "$ptr" == "No PTR"* || -z "$ptr" ]]; then
        printf '%s' "$ptr"
    else
        printf '*** (PTR Configured)'
    fi
}

curl_fetch() {
    curl -sL --connect-timeout "$CURL_CONNECT_TIMEOUT" -m "$CURL_MAX_TIME" -A "$UA_BROWSER" "$@" 2>/dev/null || true
}

dns_resolve_ip() {
    local rtype="$1" host="$2" line=""
    if command -v dig &>/dev/null; then
        while IFS= read -r line; do
            if [[ "$rtype" == "A" ]] && is_valid_ipv4 "$line"; then
                printf '%s' "$line"; return 0
            elif [[ "$rtype" == "AAAA" ]] && is_valid_ipv6 "$line"; then
                printf '%s' "$line"; return 0
            fi
        done < <(dig +short +time=2 +tries=1 "$rtype" "$host" 2>/dev/null || true)
    elif command -v host &>/dev/null; then
        while IFS= read -r line; do
            if [[ "$rtype" == "A" && "$line" == *"has address "* ]]; then
                line="${line##*has address }"
                is_valid_ipv4 "$line" && { printf '%s' "$line"; return 0; }
            elif [[ "$rtype" == "AAAA" && "$line" == *"has IPv6 address "* ]]; then
                line="${line##*has IPv6 address }"
                is_valid_ipv6 "$line" && { printf '%s' "$line"; return 0; }
            fi
        done < <(host -W 2 -t "$rtype" "$host" 2>/dev/null || true)
    fi
    return 1
}

dns_ptr() {
    local ip="$1"
    if command -v dig &>/dev/null; then
        dig +short +time=2 +tries=1 -x "$ip" 2>/dev/null | head -n1 | sed 's/\.$//' || true
    elif command -v host &>/dev/null; then
        host -W 2 "$ip" 2>/dev/null | awk '/domain name pointer/ {print $5; exit}' | sed 's/\.$//' || true
    fi
}

dns_rbl_query() {
    local query="$1"
    if command -v dig &>/dev/null; then
        dig +short +time=2 +tries=1 "$query" A 2>/dev/null | grep -E '^127\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true
    elif command -v host &>/dev/null; then
        host -W 2 -t A "$query" 2>/dev/null | grep -oE '127\.[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true
    fi
}

detect_public_ip() {
    local mode="$1" urls=() ip="" u
    if [[ "$mode" == "-4" ]]; then
        urls=("https://ipv4.icanhazip.com" "https://api.ipify.org" "https://ifconfig.me/ip")
    else
        urls=("https://ipv6.icanhazip.com" "https://api6.ipify.org" "https://ifconfig.me/ip")
    fi

    for u in "${urls[@]}"; do
        ip=$(curl -s "$mode" --connect-timeout 2 -m 4 "$u" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$mode" == "-4" ]] && is_valid_ipv4 "$ip"; then
            printf '%s' "$ip"; return 0
        elif [[ "$mode" == "-6" ]] && is_valid_ipv6 "$ip"; then
            printf '%s' "$ip"; return 0
        fi
    done
    return 1
}

check_smtp_port25() {
    local ip="$1" banner=""
    banner=$(timeout 4 bash -c '
        exec 3<>"/dev/tcp/$1/25" 2>/dev/null || exit 1
        IFS= read -r -t 3 line <&3 || line="OPEN_NO_BANNER"
        printf "QUIT\r\n" >&3 2>/dev/null || true
        exec 3<&- 3>&-
        printf "%s" "$line"
    ' _ "$ip" 2>/dev/null) || { printf 'Closed'; return 0; }

    case "$banner" in
        220*)           printf 'Open' ;;
        421*|550*|554*) printf 'Rejected' ;;
        *)              printf 'Open' ;;
    esac
}

jq_fields() {
    local file="$1" expr="$2"
    [[ ! -s "$file" ]] && return 1
    jq -r "($expr) | map(if . == null or . == \"\" then \"N/A\" else (tostring | gsub(\"[\\r\\n\\t\\u001f]\"; \" \")) end) | join(\"\\u001f\")" "$file" 2>/dev/null
}

parse_scam_html_yn() {
    local html="$1" label="$2" val=""
    val=$(sed -En "s/.*${label}<\/th>[[:space:]]*<td><div[^>]*>(Yes|No)<\/div><\/td>.*/\1/p" <<<"$html" | head -n1)
    [[ -n "$val" ]] && printf '%s' "$val" || printf 'N/A'
}

wait_with_spinner() {
    local label="$1" total=0 running=0
    local -a _jobs=()

    jobs -pr > "$BASE_TMP/.jobs" 2>/dev/null || true
    mapfile -t _jobs < "$BASE_TMP/.jobs"
    total=${#_jobs[@]}
    ((total == 0)) && return 0

    if [[ -t 2 ]]; then
        while true; do
            jobs -pr > "$BASE_TMP/.jobs" 2>/dev/null || true
            mapfile -t _jobs < "$BASE_TMP/.jobs"
            running=${#_jobs[@]}
            ((running == 0)) && break
            local frame="${SPINNER_FRAMES[FRAME_IDX % ${#SPINNER_FRAMES[@]}]}"
            FRAME_IDX=$((FRAME_IDX + 1))
            printf '%s %s%s%s  %s %s(%d/%d)%s' \
                "$CLEAR_LINE" "$C_CYAN" "$frame" "$C_RESET" "$label" \
                "$C_DIM" $((total - running)) "$total" "$C_RESET" >&2
            sleep 0.1
        done
        printf '%s' "$CLEAR_LINE" >&2
    fi
    wait 2>/dev/null || true
}

# ==============================================================================
# IATA TO COUNTRY MAPPER & UI FORMATTERS
# ==============================================================================
iata_to_country() {
    local iata="${1^^}"
    [[ ${#iata} -ne 3 ]] && return 0
    case "$iata" in
        AMS|EIN|RTM) printf 'NL' ;;
        FRA|MUC|BER|DUS|HAM|STR|CGN|NUE|LEJ|HAJ) printf 'DE' ;;
        ARN|GOT|MMX|BMA) printf 'SE' ;;
        HEL|TMP|OUL) printf 'FI' ;;
        OSL|BGO|SVG|TRD) printf 'NO' ;;
        CPH|BLL|AAL) printf 'DK' ;;
        KEF) printf 'IS' ;;
        LHR|LGW|MAN|STN|LTN|EDI|BHX|GLA|BRS) printf 'GB' ;;
        CDG|ORY|MRS|LYS|NCE|TLS|BOD|NTE|SXB) printf 'FR' ;;
        ZRH|GVA|BSL) printf 'CH' ;;
        VIE|SZG|GRZ) printf 'AT' ;;
        WAW|KRK|GDN|KTW|POZ|WRO) printf 'PL' ;;
        PRG|BRQ) printf 'CZ' ;;
        BUD) printf 'HU' ;;
        OTP|CLJ) printf 'RO' ;;
        SOF) printf 'BG' ;;
        BEG) printf 'RS' ;;
        ZAG) printf 'HR' ;;
        LJU) printf 'SI' ;;
        BTS) printf 'SK' ;;
        RIX) printf 'LV' ;;
        TLL) printf 'EE' ;;
        VNO|KUN) printf 'LT' ;;
        DUB|ORK) printf 'IE' ;;
        BRU|CRL) printf 'BE' ;;
        LUX) printf 'LU' ;;
        MAD|BCN|AGP|VLC|PMI|SVQ|BIO) printf 'ES' ;;
        LIS|OPO) printf 'PT' ;;
        MXP|LIN|FCO|BGY|VCE|BLQ|NAP|TRN|PMO) printf 'IT' ;;
        ATH|SKG) printf 'GR' ;;
        LCA) printf 'CY' ;;
        MLA) printf 'MT' ;;
        KIV) printf 'MD' ;;
        SKP) printf 'MK' ;;
        TIA) printf 'AL' ;;
        SJJ) printf 'BA' ;;
        IST|SAW|ESB|AYT|ADB) printf 'TR' ;;
        KBP|IEV|LWO|ODS) printf 'UA' ;;
        SVO|DME|VKO|LED|KZN|SVX|OVB|AER|ROV) printf 'RU' ;;
        ALA|NQZ) printf 'KZ' ;;
        TAS) printf 'UZ' ;;
        EVN) printf 'AM' ;;
        TBS) printf 'GE' ;;
        GYD) printf 'AZ' ;;
        TLV|HFA) printf 'IL' ;;
        DXB|AUH|SHJ) printf 'AE' ;;
        DOH) printf 'QA' ;;
        RUH|JED|DMM) printf 'SA' ;;
        MCT) printf 'OM' ;;
        BAH) printf 'BH' ;;
        KWI) printf 'KW' ;;
        CAI) printf 'EG' ;;
        LOS) printf 'NG' ;;
        NBO) printf 'KE' ;;
        JNB|CPT|DUR) printf 'ZA' ;;
        IAD|JFK|EWR|LAX|SFO|SJC|ORD|DFW|MIA|ATL|SEA|DEN|BOS|PHX|IAH|MSP|DTW|PHL|CLT|SLC|LAS|MCO|PDX|BNA|RDU|MCI|CMH|IND|PIT|STL|BUF|AUS|SAT|TPA|JAX|DCA|BWI|SAN|SMF|HNL|ANC) printf 'US' ;;
        YYZ|YVR|YUL|YYC|YOW|YEG|YWG|YHZ) printf 'CA' ;;
        MEX|QRO|GDL|MTY) printf 'MX' ;;
        BOG|MDE) printf 'CO' ;;
        LIM) printf 'PE' ;;
        GRU|GIG|VCP|BSB|CNF|POA|REC|FOR|SSA|CWB) printf 'BR' ;;
        EZE|AEP|COR) printf 'AR' ;;
        SCL) printf 'CL' ;;
        NRT|HND|KIX|ITM|NGO|FUK|CTS) printf 'JP' ;;
        ICN|GMP|PUS) printf 'KR' ;;
        SIN) printf 'SG' ;;
        HKG) printf 'HK' ;;
        TPE|KHH) printf 'TW' ;;
        BKK|DMK|HKT) printf 'TH' ;;
        KUL|JHB) printf 'MY' ;;
        CGK|SUB) printf 'ID' ;;
        MNL|CEB) printf 'PH' ;;
        SGN|HAN) printf 'VN' ;;
        BOM|DEL|BLR|MAA|HYD|CCU|AMD|PNQ) printf 'IN' ;;
        KHI|LHE|ISB) printf 'PK' ;;
        SYD|MEL|BNE|PER|ADL|CBR) printf 'AU' ;;
        AKL|WLG|CHC) printf 'NZ' ;;
        *) printf '' ;;
    esac
}

print_box_line() {
    local left_ascii="$1" left_styled="$2" right_ascii="$3" right_styled="$4"
    local gap=$((72 - ${#left_ascii} - ${#right_ascii}))
    ((gap < 1)) && gap=1
    local pad=""
    printf -v pad '%*s' "$gap" ""
    printf ' %s│%s  %s%s%s  %s│%s\n' \
        "$C_BAR" "$C_RESET" "$left_styled" "$pad" "$right_styled" "$C_BAR" "$C_RESET"
}

print_section() {
    local title="$1"
    local rem=$((73 - ${#title}))
    ((rem < 3)) && rem=3
    local rule=""
    printf -v rule '%*s' "$rem" ""
    rule="${rule// /─}"
    printf '\n %s──%s %s%s%s %s%s%s\n' \
        "$C_BAR" "$C_RESET" "$C_CYAN" "$title" "$C_RESET" "$C_DIM" "$rule" "$C_RESET"
}

classify_ip_type() {
    local val="${1,,}"
    case "$val" in
        *hosting*|*datacenter*|*dch*|*transit*|*cloud*|*server*|*colocation*|*vpn*|*tor*|*socks*|*proxy*|*anonym*|*cdn*|*content*|*spider*|*crawler*|*robot*|*bot*|ses)
            printf 'Hosting' ;;
        *line*|*fixed*|*dialup*|*isp*|*residential*|*home*|*dsl*|*cable*|*satellite*|*telecom*|*mobile*|*mob*|*cellular*|*wireless*)
            printf 'ISP' ;;
        *business*|*commercial*|*corporate*|*bank*|*edu*|*university*|*school*|*college*|*gov*|*mil*|com|org)
            printf 'Business' ;;
        *)
            printf 'Unknown' ;;
    esac
}

# Exact 11-column visual width: clean dot-pill style
format_type_badge() {
    local val="${1,,}"
    case "$val" in
        *hosting*|*datacenter*|*dch*|*transit*|*cloud*|*server*|*colocation*)
            printf '%s● %-9s%s' "$C_RED" "Hosting" "$C_RESET" ;;
        *vpn*|*tor*|*socks*|*proxy*|*anonym*)
            printf '%s● %-9s%s' "$C_RED" "Proxy/VPN" "$C_RESET" ;;
        *cdn*|*content*)
            printf '%s● %-9s%s' "$C_RED" "CDN" "$C_RESET" ;;
        *spider*|*crawler*|*robot*|*bot*|ses)
            printf '%s● %-9s%s' "$C_RED" "Crawler" "$C_RESET" ;;
        *line*|*fixed*|*dialup*)
            printf '%s● %-9s%s' "$C_GREEN" "Line" "$C_RESET" ;;
        *isp*|*residential*|*home*|*dsl*|*cable*|*satellite*|*telecom*)
            printf '%s● %-9s%s' "$C_GREEN" "ISP" "$C_RESET" ;;
        *mobile*|*mob*|*cellular*|*wireless*)
            printf '%s● %-9s%s' "$C_GREEN" "Mobile" "$C_RESET" ;;
        *business*|*commercial*|*corporate*|*bank*|com|org)
            printf '%s● %-9s%s' "$C_YELLOW" "Business" "$C_RESET" ;;
        *edu*|*university*|*school*|*college*)
            printf '%s● %-9s%s' "$C_YELLOW" "Edu" "$C_RESET" ;;
        *gov*|*mil*)
            printf '%s● %-9s%s' "$C_YELLOW" "Gov" "$C_RESET" ;;
        *)
            printf '%s·          %s' "$C_DIM" "$C_RESET" ;;
    esac
}

draw_score_bar() {
    local label="$1" score="$2" disp_val="$3" level_txt="$4"
    local width=32 filled empty
    filled=$(awk -v s="$score" -v w="$width" 'BEGIN {
        if (s <= 0) { print 0; exit }
        f = int((s * w / 100) + 0.5)
        if (f < 1) f = 1
        if (f > w) f = w
        print f
    }')
    empty=$((width - filled))

    local fill_color="$C_GREEN" txt_color="$C_GREEN"
    case "$level_txt" in
        High|VeryHigh|DoS|Risky|HighRisk)
            fill_color="$C_RED"; txt_color="$C_RED" ;;
        Medium|Elevated|Suspicious)
            fill_color="$C_YELLOW"; txt_color="$C_YELLOW" ;;
    esac

    local bar_fill="" bar_empty=""
    if ((filled > 0)); then
        printf -v bar_fill '%*s' "$filled" ""
        bar_fill="${bar_fill// /█}"
    fi
    if ((empty > 0)); then
        printf -v bar_empty '%*s' "$empty" ""
        bar_empty="${bar_empty// /░}"
    fi

    printf ' %s%-15s%s%s%s%s%s%s%s  %s%s%8s%s  %s%s%s\n' \
        "$C_CYAN" "${label}:" "$C_RESET" \
        "$fill_color" "$bar_fill" "$C_RESET" \
        "$C_DIM" "$bar_empty" "$C_RESET" \
        "$txt_color" "$C_BOLD" "$disp_val" "$C_RESET" \
        "$txt_color" "$level_txt" "$C_RESET"
}

# Exact 8-column visual width (explicit spaces for UTF-8 chars)
fmt_bool() {
    case "${1:-N/A}" in
        true|Yes|yes|1) printf '%s● %-6s%s' "$C_RED" "Yes" "$C_RESET" ;;
        false|No|no|0)  printf '%s%-8s%s' "$C_GREEN" "No" "$C_RESET" ;;
        *)              printf '%s·       %s' "$C_DIM" "$C_RESET" ;;
    esac
}

fmt_reg() {
    local cc="${1:-}"
    if [[ -n "$cc" && "$cc" != "null" && "$cc" != "N/A" && ${#cc} -eq 2 ]]; then
        printf '%s%-8s%s' "$C_GREEN" "[${cc^^}]" "$C_RESET"
    else
        printf '%s·       %s' "$C_DIM" "$C_RESET"
    fi
}

# Exact 11-column visual width for Section V
fmt_srv_status() {
    case "${1:-}" in
        Yes)      printf '%s✔ %-9s%s' "$C_GREEN"  "Allow"    "$C_RESET" ;;
        Clean*)   printf '%s✔ %-9s%s' "$C_GREEN"  "Clean"    "$C_RESET" ;;
        OrigOnly) printf '%s~ %-9s%s' "$C_YELLOW" "OrigOnly" "$C_RESET" ;;
        Captcha*) printf '%s! %-9s%s' "$C_YELLOW" "Captcha"  "$C_RESET" ;;
        NoPrem)   printf '%s✘ %-9s%s' "$C_RED"    "NoPrem"   "$C_RESET" ;;
        Block)    printf '%s✘ %-9s%s' "$C_RED"    "Blocked"  "$C_RESET" ;;
        NoIPv6)   printf '%s· %-9s%s' "$C_DIM"    "NoIPv6"   "$C_RESET" ;;
        Error)    printf '%s· %-9s%s' "$C_DIM"    "Error"    "$C_RESET" ;;
        *)        printf '%s·          %s' "$C_DIM" "$C_RESET" ;;
    esac
}

fmt_srv_region() {
    local reg="${1:-}"
    case "$reg" in
        ""|N/A|null)
            printf '%s·          %s' "$C_DIM" "$C_RESET" ;;
        OK)
            printf '%s▸ %s%-9s%s' "$C_BAR" "$C_BOLD" "Global" "$C_RESET" ;;
        *)
            printf '%s▸ %s%-9s%s' "$C_BAR" "$C_BOLD" "${reg^^}" "$C_RESET" ;;
    esac
}

fmt_srv_type() {
    case "${1:-}" in
        Native)       printf '%s%-11s%s' "$C_GREEN"  "Native"   "$C_RESET" ;;
        200*)         printf '%s%-11s%s' "$C_GREEN"  "HTTP 200" "$C_RESET" ;;
        GoogleDB)     printf '%s%-11s%s' "$C_YELLOW" "GoogleDB" "$C_RESET" ;;
        ViaDNS|Proxy) printf '%s%-11s%s' "$C_YELLOW" "ViaDNS"   "$C_RESET" ;;
        429*)         printf '%s%-11s%s' "$C_YELLOW" "HTTP 429" "$C_RESET" ;;
        HTTP*)        printf '%s%-11s%s' "$C_RED"    "$1"       "$C_RESET" ;;
        Err)          printf '%s%-11s%s' "$C_DIM"    "Error"    "$C_RESET" ;;
        *)            printf '%s·          %s' "$C_DIM" "$C_RESET" ;;
    esac
}

# ==============================================================================
# COLLECTORS (PARALLEL BACKGROUND TASKS)
# ==============================================================================
fetch_maxmind_token() {
    local mm_page csrf
    mm_page=$(curl_fetch -c "$BASE_TMP/mm_cookies" "https://www.maxmind.com/en/geoip-web-services-demo")
    if [[ "$mm_page" =~ value=\"([0-9a-f]+)\"\ name=\"csrf_token\" ]]; then
        csrf="${BASH_REMATCH[1]}"
        curl_fetch -X POST -b "$BASE_TMP/mm_cookies" -H "X-CSRF-Token: $csrf" \
            "https://www.maxmind.com/geoip2/demo/token" \
            | jq -r '.token // empty' > "$BASE_TMP/mm_token" 2>/dev/null || true
    fi
}

fetch_ip_databases() {
    local ipv_mode="$1" target_ip="$2" is_local="$3" tmp_dir="$4"

    (
        if [[ -s "$BASE_TMP/mm_token" ]]; then
            local mmt
            mmt=$(<"$BASE_TMP/mm_token")
            curl_fetch -H "Authorization: Bearer $mmt" \
                "https://geoip.maxmind.com/geoip/v2.1/city/${target_ip}?demo=1" > "$tmp_dir/maxmind_direct.json"
        fi
        curl_fetch "https://ipinfo.check.place/${target_ip}?lang=en" > "$tmp_dir/maxmind.json"
        curl_fetch "https://stat.ripe.net/data/prefix-overview/data.json?resource=${target_ip}" > "$tmp_dir/ripe_asn.json"
        curl_fetch "https://stat.ripe.net/data/rir-stats-country/data.json?resource=${target_ip}" > "$tmp_dir/ripe_reg.json"
    ) &

    (
        local url="https://ipinfo.io/widget/demo/${target_ip}"
        [[ "$ipv_mode" == "-6" ]] && url="https://v6.ipinfo.io/widget/demo/${target_ip}"
        curl_fetch -H "Referer: https://ipinfo.io/" "$url" > "$tmp_dir/ipinfo_widget.json"
    ) &

    (
        local reg_key="sb69ksjcajfs4c"
        curl_fetch --compressed -H "Origin: https://ipregistry.co" -H "Referer: https://ipregistry.co/" \
            "https://api.ipregistry.co/${target_ip}?hostname=true&key=${reg_key}" > "$tmp_dir/ipregistry.json"
    ) &

    (
        curl_fetch "https://api.ipapi.is/?q=${target_ip}" > "$tmp_dir/ipapi_is.json"
        if ! jq -e '.asn' "$tmp_dir/ipapi_is.json" &>/dev/null; then
            curl_fetch "https://ipinfo.check.place/${target_ip}?db=ipapi" > "$tmp_dir/ipapi_is.json"
        fi
    ) &

    curl_fetch "https://api.ipquery.io/${target_ip}" > "$tmp_dir/ipquery.json" &
    curl_fetch "https://proxycheck.io/v2/${target_ip}?vpn=1&asn=1&risk=1" > "$tmp_dir/proxycheck.json" &
    curl_fetch -H "Origin: https://ip-api.com" \
        "https://demo.ip-api.com/json/${target_ip}?fields=66842623" > "$tmp_dir/ip_api.json" &

    (
        curl_fetch "https://ipinfo.check.place/${target_ip}?db=scamalytics" > "$tmp_dir/scamalytics.json"
        if ! jq -e '.scamalytics.scamalytics_score' "$tmp_dir/scamalytics.json" &>/dev/null; then
            curl_fetch "https://scamalytics.com/ip/${target_ip}" > "$tmp_dir/scamalytics.html"
        fi
    ) &

    (
        curl_fetch "https://ipinfo.check.place/${target_ip}?db=ip2location" > "$tmp_dir/ip2location.json"
        curl_fetch "https://api.ip2location.io/?ip=${target_ip}" > "$tmp_dir/ip2loc_direct.json"
    ) &

    (
        curl_fetch "https://ipinfo.check.place/${target_ip}?db=ipdata" > "$tmp_dir/ipdata.json"
        if ! jq -e '.ip // .country_code' "$tmp_dir/ipdata.json" &>/dev/null; then
            local ipd_key
            ipd_key=$(curl_fetch "https://ipdata.co" | grep -oE 'api-key=[a-zA-Z0-9]+' | head -n1 | cut -d= -f2 || true)
            [[ -n "$ipd_key" ]] && curl_fetch -H "Referer: https://ipdata.co/" \
                "https://api.ipdata.co/${target_ip}?api-key=${ipd_key}" > "$tmp_dir/ipdata.json"
        fi
    ) &

    curl_fetch "https://ipinfo.check.place/${target_ip}?db=abuseipdb" > "$tmp_dir/abuseipdb.json" &
    curl_fetch "https://ipinfo.check.place/${target_ip}?db=ipqualityscore" > "$tmp_dir/ipqs.json" &

    (
        if ((is_local == 1)); then
            local dbip_key
            dbip_key=$(curl_fetch "$ipv_mode" "https://db-ip.com/api/core/" \
                | sed -n 's/.*data-api-key="\([^"]*\)".*/\1/p' | head -n1 || true)
            [[ -n "$dbip_key" ]] && curl_fetch "$ipv_mode" \
                -H "Origin: https://db-ip.com" -H "Referer: https://db-ip.com/" \
                "https://api.db-ip.com/v2/${dbip_key}/self" > "$tmp_dir/dbip.json"
        fi
        [[ ! -s "$tmp_dir/dbip.json" ]] && curl_fetch "https://api.db-ip.com/v2/free/${target_ip}" > "$tmp_dir/dbip.json"
    ) &

    (
        dns_ptr "$target_ip" > "$tmp_dir/ptr.txt"
    ) &
}

fetch_streaming_and_ai() {
    local ipv_mode="$1" tmp_dir="$2"

    # YouTube & Gemini
    (
        local yt_sw gl prem_res
        yt_sw=$(curl_fetch "$ipv_mode" "https://www.youtube.com/sw.js_data")
        yt_sw="${yt_sw#")]}'"}"
        gl=$(jq -r '.[0][2][0][0][1] // empty' <<<"$yt_sw" 2>/dev/null || true)
        prem_res=$(curl_fetch "$ipv_mode" "https://www.youtube.com/youtubei/v1/browse" \
            -H "Content-Type: application/json" \
            -d '{"context":{"client":{"clientName":"MWEB","clientVersion":"2.20261020.00.00","hl":"en","gl":"US"}},"browseId":"SPunlimited"}')

        if [[ -z "$yt_sw" && -z "$prem_res" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/srv_youtube" || echo "Error|N/A|N/A" > "$tmp_dir/srv_youtube"
        elif [[ "$prem_res" == *"premiumPurchaseButtonRenderer"* ]]; then
            echo "Yes|${gl:-US}|Native" > "$tmp_dir/srv_youtube"
        elif jq -e '.responseContext' <<<"$prem_res" &>/dev/null; then
            echo "NoPrem|${gl:-N/A}|GoogleDB" > "$tmp_dir/srv_youtube"
        else
            echo "Error|${gl:-N/A}|N/A" > "$tmp_dir/srv_youtube"
        fi

        local g_res g_cc=""
        g_res=$(curl_fetch "$ipv_mode" "https://accounts.google.com/v3/signin/identifier?flowName=GlifSetupAndroid")
        [[ "$g_res" =~ name=\"region\"\ value=\"([^\"]*)\" ]] && g_cc="${BASH_REMATCH[1]}"
        [[ -z "$g_cc" ]] && g_cc="$gl"
        if [[ -z "$g_res" && -z "$g_cc" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/ai_gemini" || echo "Error|N/A|N/A" > "$tmp_dir/ai_gemini"
        elif [[ -n "$g_cc" && ! "$g_cc" =~ ^(RU|BY|CN|HK|IR|KP|CU|SY)$ ]]; then
            echo "Yes|${g_cc}|Native" > "$tmp_dir/ai_gemini"
        else
            echo "Block|${g_cc:-N/A}|GoogleDB" > "$tmp_dir/ai_gemini"
        fi
    ) &

    # TikTok
    (
        local tt_res tt_reg
        tt_res=$(curl_fetch "$ipv_mode" "https://www.tiktok.com/api/v1/web-cookie-privacy/config?appId=1988")
        tt_reg=$(jq -r '.body.appProps.region // empty' <<<"$tt_res" 2>/dev/null || true)
        if [[ -z "$tt_res" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/srv_tiktok" || echo "Error|N/A|N/A" > "$tmp_dir/srv_tiktok"
        elif [[ -n "$tt_reg" && ! "$tt_reg" =~ ^(RU|BY|CN|IR|KP|IN)$ ]]; then
            echo "Yes|${tt_reg}|Native" > "$tmp_dir/srv_tiktok"
        else
            echo "Block|${tt_reg:-N/A}|N/A" > "$tmp_dir/srv_tiktok"
        fi
    ) &

    # Netflix + Netflix OCA CDN (dual title check: non-original + original)
    (
        local nf_fast nf_reg nf_url node="" iata="" oca_cc=""
        nf_fast=$(curl_fetch "$ipv_mode" "https://api.fast.com/netflix/speedtest/v2?https=true&token=YXNkZmFzZGxmbnNkYWZoYXNkZmhrYWxm&urlCount=1")
        nf_reg=$(jq -r '.client.location.country // empty' <<<"$nf_fast" 2>/dev/null || true)
        oca_cc=$(jq -r '.targets[0].location.country // empty' <<<"$nf_fast" 2>/dev/null || true)
        nf_url=$(jq -r '.targets[0].url // empty' <<<"$nf_fast" 2>/dev/null || true)
        if [[ "$nf_url" =~ ^https://ipv[46]-([a-z0-9]+-([a-z]{3})[0-9]+[a-z0-9-]*)\. ]]; then
            node="${BASH_REMATCH[1]}"
            iata="${BASH_REMATCH[2]^^}"
        fi
        [[ -z "$oca_cc" && -n "$iata" ]] && oca_cc=$(iata_to_country "$iata")
        printf '%s|%s\n' "${oca_cc:--}" "${node:-${iata:--}}" > "$tmp_dir/cdn_netflix"

        local nf_code nf_orig
        nf_code=$(curl_fetch "$ipv_mode" -o /dev/null -w "%{http_code}" "https://www.netflix.com/title/81280792")
        nf_orig=$(curl_fetch "$ipv_mode" -o /dev/null -w "%{http_code}" "https://www.netflix.com/title/80018499")
        if [[ ("$nf_code" == "000" || -z "$nf_code") && ("$nf_orig" == "000" || -z "$nf_orig") ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/srv_netflix" || echo "Error|N/A|N/A" > "$tmp_dir/srv_netflix"
        elif [[ "$nf_code" == "200" ]]; then
            echo "Yes|${nf_reg:-OK}|Native" > "$tmp_dir/srv_netflix"
        elif [[ "$nf_orig" == "200" ]]; then
            echo "OrigOnly|${nf_reg:-N/A}|Proxy" > "$tmp_dir/srv_netflix"
        else
            echo "Block|${nf_reg:-N/A}|HTTP ${nf_orig}" > "$tmp_dir/srv_netflix"
        fi
    ) &

    # Disney+
    (
        local dp_res dp_reg dp_ok
        dp_res=$(curl_fetch "$ipv_mode" "https://disney.api.edge.bamgrid.com/graph/v1/device/graphql" \
            -H "Authorization: Bearer ZGlzbmV5JmFuZHJvaWQmMS4wLjA.bkeb0m230uUhv8qrAXuNu39tbE_mD5EEhM_NAcohjyA" \
            -H "Content-Type: application/json" \
            -d '{"query":"mutation registerDevice($registerDevice: RegisterDeviceInput!) { registerDevice(registerDevice: $registerDevice) { __typename } }","variables":{"registerDevice":{"applicationRuntime":"android","attributes":{"operatingSystem":"Android","operatingSystemVersion":"13"},"deviceFamily":"android","deviceLanguage":"en","deviceProfile":"phone","devicePlatformId":"android"}},"operationName":"registerDevice"}')
        dp_reg=$(jq -r '.extensions.sdk.session.location.countryCode // empty' <<<"$dp_res" 2>/dev/null || true)
        dp_ok=$(jq -r '.extensions.sdk.session.inSupportedLocation // empty' <<<"$dp_res" 2>/dev/null || true)
        if [[ -z "$dp_res" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/srv_disney" || echo "Error|N/A|N/A" > "$tmp_dir/srv_disney"
        elif [[ "$dp_ok" == "true" ]]; then
            echo "Yes|${dp_reg}|Native" > "$tmp_dir/srv_disney"
        elif jq -e '.extensions.sdk.session' <<<"$dp_res" &>/dev/null; then
            echo "Block|${dp_reg:-N/A}|N/A" > "$tmp_dir/srv_disney"
        else
            echo "Error|${dp_reg:-N/A}|N/A" > "$tmp_dir/srv_disney"
        fi
    ) &

    # Spotify
    (
        local sp_res sp_reg sp_ok
        sp_res=$(curl_fetch "$ipv_mode" -H "X-Client-Id: 9a8d2f0ce77a4e248bb71fefcb557637" \
            "https://spclient.wg.spotify.com/signup/public/v1/account/?validate=1&key=142b583129b2df829de3656f9eb484e6")
        sp_reg=$(jq -r '.country // empty' <<<"$sp_res" 2>/dev/null || true)
        sp_ok=$(jq -r '.is_country_launched // empty' <<<"$sp_res" 2>/dev/null || true)
        if [[ -z "$sp_res" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/srv_spotify" || echo "Error|N/A|N/A" > "$tmp_dir/srv_spotify"
        elif [[ "$sp_ok" == "true" ]]; then
            echo "Yes|${sp_reg}|Native" > "$tmp_dir/srv_spotify"
        elif [[ -n "$sp_ok" ]]; then
            echo "Block|${sp_reg:-N/A}|N/A" > "$tmp_dir/srv_spotify"
        else
            echo "Error|${sp_reg:-N/A}|N/A" > "$tmp_dir/srv_spotify"
        fi
    ) &

    # Twitch
    (
        local tw_res tw_reg
        tw_res=$(curl_fetch "$ipv_mode" "https://gql.twitch.tv/gql" \
            -H "Client-Id: kimne78kx3ncx6brgo4mv6wki5h1ko" -H "Content-Type: application/json" \
            -d '[{"operationName":"VerifyEmail_CurrentUser","variables":{},"extensions":{"persistedQuery":{"version":1,"sha256Hash":"f9e7dcdf7e99c314c82d8f7f725fab5f99d1df3d7359b53c9ae122deec590198"}}}]')
        tw_reg=$(jq -r '.[0].data.requestInfo.countryCode // empty' <<<"$tw_res" 2>/dev/null || true)
        if [[ -z "$tw_res" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/srv_twitch" || echo "Error|N/A|N/A" > "$tmp_dir/srv_twitch"
        elif [[ -n "$tw_reg" ]]; then
            echo "Yes|${tw_reg}|Native" > "$tmp_dir/srv_twitch"
        elif jq -e '.[0].data.requestInfo' <<<"$tw_res" &>/dev/null; then
            echo "Block|N/A|N/A" > "$tmp_dir/srv_twitch"
        else
            echo "Error|N/A|N/A" > "$tmp_dir/srv_twitch"
        fi
    ) &

    # ChatGPT / OpenAI
    (
        local oa_res oa_code oa_reg=""
        oa_res=$(curl_fetch "$ipv_mode" -X POST \
            -H "Content-Type: application/json" \
            -H "Statsig-Api-Key: client-zUdXdSTygXJdzoE0sWTkP8GKTVsUMF2IRM7ShVO2JAG" \
            -d '{}' \
            "https://ab.chatgpt.com/v1/initialize")
        [[ "$oa_res" =~ \"derived_fields\":\{[^\}]*\"country\":\"([^\"]*)\" ]] && oa_reg="${BASH_REMATCH[1]}"
        oa_code=$(curl_fetch "$ipv_mode" -o /dev/null -w "%{http_code}" "https://api.openai.com/v1/models")
        if [[ "$oa_code" == "000" || -z "$oa_code" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/ai_chatgpt" || echo "Error|N/A|N/A" > "$tmp_dir/ai_chatgpt"
        elif [[ "$oa_code" == "401" && ! "${oa_reg:-}" =~ ^(RU|BY|CN|HK|IR|KP|CU|SY)$ ]]; then
            echo "Yes|${oa_reg:-OK}|Native" > "$tmp_dir/ai_chatgpt"
        else
            echo "Block|${oa_reg:-N/A}|N/A" > "$tmp_dir/ai_chatgpt"
        fi
    ) &

    # Claude
    (
        local cl_res cl_code cl_reg
        cl_res=$(curl_fetch "$ipv_mode" \
            -A "Claude com.anthropic.claude/1.261023.20 (Android 30) Claude/1.261023.20" \
            -H "Anthropic-Client-Platform: android" "https://claude.ai/api/bootstrap")
        cl_reg=$(jq -r '.statsig.user.country // empty' <<<"$cl_res" 2>/dev/null || true)
        cl_code=$(curl_fetch "$ipv_mode" -o /dev/null -w "%{http_code}" "https://api.anthropic.com/v1/models")
        if [[ "$cl_code" == "000" || -z "$cl_code" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/ai_claude" || echo "Error|N/A|N/A" > "$tmp_dir/ai_claude"
        elif [[ "$cl_code" == "401" && ! "${cl_reg:-}" =~ ^(RU|BY|CN|HK|IR|KP|CU|SY)$ ]]; then
            echo "Yes|${cl_reg:-OK}|Native" > "$tmp_dir/ai_claude"
        else
            echo "Block|${cl_reg:-N/A}|N/A" > "$tmp_dir/ai_claude"
        fi
    ) &

    # Grok (xAI)
    (
        local gk_code
        gk_code=$(curl_fetch "$ipv_mode" -o /dev/null -w "%{http_code}" "https://api.x.ai/v1/models")
        if [[ "$gk_code" == "000" || -z "$gk_code" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|N/A" > "$tmp_dir/ai_grok" || echo "Error|N/A|N/A" > "$tmp_dir/ai_grok"
        elif [[ "$gk_code" == "401" ]]; then
            echo "Yes|OK|Native" > "$tmp_dir/ai_grok"
        else
            echo "Block|N/A|N/A" > "$tmp_dir/ai_grok"
        fi
    ) &
}

fetch_cdn_and_web() {
    local ipv_mode="$1" tmp_dir="$2"

    (
        local cf_meta cf_cc cf_iata
        cf_meta=$(curl_fetch "$ipv_mode" -H "Referer: https://speed.cloudflare.com" "https://speed.cloudflare.com/meta")
        cf_cc=$(jq -r '.colo.cca2 // empty' <<<"$cf_meta" 2>/dev/null || true)
        cf_iata=$(jq -r '.colo.iata // empty' <<<"$cf_meta" 2>/dev/null || true)
        printf '%s|%s\n' "${cf_cc:--}" "${cf_iata:--}" > "$tmp_dir/cdn_cloudflare"
        if [[ -z "$cf_meta" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|Err" > "$tmp_dir/cdn_cf" || echo "Error|N/A|Err" > "$tmp_dir/cdn_cf"
        elif [[ -n "$cf_iata" ]]; then
            echo "Clean|${cf_cc:-OK}|200 OK" > "$tmp_dir/cdn_cf"
        else
            echo "Block|N/A|Err" > "$tmp_dir/cdn_cf"
        fi
    ) &

    (
        local yt_map node="" iata="" cc=""
        yt_map=$(curl_fetch "$ipv_mode" "https://redirector.googlevideo.com/report_mapping?di=no")
        [[ "$yt_map" =~ =\>\ ([^[:space:]]+) ]] && node="${BASH_REMATCH[1]}"
        node="${node%%.*}"
        if [[ "$node" =~ ^([a-z]{3})[0-9] || "$node" =~ ^[a-z]+-([a-z]{3})[0-9] || "$node" =~ ^[a-z]{2}([a-z]{3})[a-z]-[a-z0-9]+$ ]]; then
            iata="${BASH_REMATCH[1]^^}"
        fi
        [[ -n "$iata" ]] && cc=$(iata_to_country "$iata")
        printf '%s|%s\n' "${cc:--}" "${node:-${iata:--}}" > "$tmp_dir/cdn_youtube"
    ) &

    (
        local fs_hdr pop="" iata="" cc=""
        fs_hdr=$(curl_fetch "$ipv_mode" -I "https://www.fastly.com/robots.txt" | tr -d '\r')
        if [[ "$fs_hdr" =~ [Xx]-[Ss]erved-[Bb]y:\ *([^\r\n]+) ]]; then
            pop="${BASH_REMATCH[1]##*,}"
            pop="${pop//[[:space:]]/}"
            pop="${pop#cache-}"
            [[ "${pop^^}" =~ -([A-Z]{3})$ ]] && iata="${BASH_REMATCH[1]}"
        fi
        [[ -n "$iata" ]] && cc=$(iata_to_country "$iata")
        printf '%s|%s\n' "${cc:--}" "${pop:--}" > "$tmp_dir/cdn_fastly"
    ) &

    (
        local gs_out gs_code=""
        gs_out=$(curl_fetch "$ipv_mode" -H "Cookie: SOCS=CAI" \
            -w "\nCODE:%{http_code}\n" "https://www.google.com/search?q=cats")
        [[ "$gs_out" =~ CODE:([0-9]{3}) ]] && gs_code="${BASH_REMATCH[1]}"
        if [[ -z "$gs_code" || "$gs_code" == "000" ]]; then
            [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6|N/A|Err" > "$tmp_dir/cdn_google" || echo "Error|N/A|Err" > "$tmp_dir/cdn_google"
        elif [[ "$gs_out" == *"/sorry/"* || "$gs_out" == *"g-recaptcha"* || "$gs_code" == "429" ]]; then
            echo "Captcha|N/A|429" > "$tmp_dir/cdn_google"
        elif [[ "$gs_code" == "200" ]]; then
            echo "Clean|OK|200 OK" > "$tmp_dir/cdn_google"
        else
            echo "Block|N/A|HTTP ${gs_code}" > "$tmp_dir/cdn_google"
        fi
    ) &
}

fetch_mail_checks() {
    local ipv_mode="$1" tmp_dir="$2"
    local rtype="A"
    [[ "$ipv_mode" == "-6" ]] && rtype="AAAA"

    local m_item
    for m_item in "${MAIL_PROVIDERS[@]}"; do
        (
            local m_name m_host target_addr=""
            IFS='|' read -r m_name m_host <<<"$m_item"
            target_addr=$(dns_resolve_ip "$rtype" "$m_host" || true)
            if [[ -z "$target_addr" ]]; then
                [[ "$ipv_mode" == "-6" ]] && echo "NoIPv6" > "$tmp_dir/mail_${m_name}" || echo "NoDNS" > "$tmp_dir/mail_${m_name}"
            else
                check_smtp_port25 "$target_addr" > "$tmp_dir/mail_${m_name}"
            fi
        ) &
    done
}

fetch_dnsbl_checks() {
    local target_ip="$1" tmp_dir="$2"
    mkdir -p "$tmp_dir/rbl_listed" "$tmp_dir/rbl_skipped"

    local rev_ip=""
    rev_ip=$(reverse_ip_for_rbl "$target_ip" || true)
    [[ -z "$rev_ip" ]] && return 0

    local -a rbl_list=()
    if [[ "$target_ip" == *":"* ]]; then
        rbl_list=("${RBL_LIST_V6[@]}")
    else
        rbl_list=("${RBL_LIST_V4[@]}")
    fi

    local rbl
    for rbl in "${rbl_list[@]}"; do
        (
            local res=""
            res=$(dns_rbl_query "${rev_ip}.${rbl}")
            [[ -z "$res" ]] && exit 0
            if [[ "$rbl" == "zen.spamhaus.org" && "$res" =~ ^127\.255\.255\.25[245]$ ]]; then
                printf '%s\n' "$res" > "$tmp_dir/rbl_skipped/${rbl}"
            elif [[ "$res" =~ ^127\.0\.0\.[0-9]+$ && "$res" != "127.0.0.255" ]]; then
                printf '%s\n' "$rbl" > "$tmp_dir/rbl_listed/${rbl}"
            fi
        ) &
    done
}

# ==============================================================================
# SINGLE-PASS DATA PARSER (POPULATES CALLER'S ASSOCIATIVE ARRAY `R`)
# ==============================================================================
parse_stack_data() {
    local target_ip="$1" ipv_label="$2" is_local="$3" tmp_dir="$4"
    local US=$'\x1f' line=""

    local mm_asn="N/A" mm_org="N/A" mm_city="N/A" mm_postal="N/A" mm_cc="N/A" mm_cname="N/A" mm_tz="N/A" mm_utype="N/A"
    if line=$(jq_fields "$tmp_dir/maxmind_direct.json" '[
        .traits.autonomous_system_number, .traits.autonomous_system_organization,
        .city.names.en, .postal.code, .country.iso_code, .country.names.en,
        .location.time_zone, .traits.user_type
    ]'); then
        IFS="$US" read -r mm_asn mm_org mm_city mm_postal mm_cc mm_cname mm_tz mm_utype <<<"$line" || true
    fi

    local m2_asn="N/A" m2_org="N/A" m2_city="N/A" m2_postal="N/A" m2_cc="N/A" m2_cname="N/A" m2_regcc="N/A" m2_tz="N/A"
    if line=$(jq_fields "$tmp_dir/maxmind.json" '[
        .ASN.AutonomousSystemNumber, .ASN.AutonomousSystemOrganization,
        .City.Name, .City.PostalCode, .Country.IsoCode, .Country.Name,
        .Country.RegisteredCountry.IsoCode, .City.Location.TimeZone
    ]'); then
        IFS="$US" read -r m2_asn m2_org m2_city m2_postal m2_cc m2_cname m2_regcc m2_tz <<<"$line" || true
    fi

    local rp_asn="N/A" rp_org="N/A" rp_regcc="N/A"
    if line=$(jq_fields "$tmp_dir/ripe_asn.json" '[
        .data.asns[0].asn, (.data.asns[0].holder // "" | sub("^\\S+ - "; ""))
    ]'); then
        IFS="$US" read -r rp_asn rp_org <<<"$line" || true
    fi
    if line=$(jq_fields "$tmp_dir/ripe_reg.json" '[.data.located_resources[0].location]'); then
        rp_regcc="$line"
    fi

    local inf_asn="N/A" inf_org="N/A" inf_city="N/A" inf_postal="N/A" inf_cc="N/A" inf_loc="N/A" inf_utype="N/A" inf_ctype="N/A"
    if line=$(jq_fields "$tmp_dir/ipinfo_widget.json" '[
        .data.asn.asn, .data.asn.name, .data.city, .data.postal,
        .data.country, .data.loc, .data.asn.type, .data.company.type
    ]'); then
        IFS="$US" read -r inf_asn inf_org inf_city inf_postal inf_cc inf_loc inf_utype inf_ctype <<<"$line" || true
    fi

    local ipa_status="N/A" ipa_as="N/A" ipa_org="N/A" ipa_city="N/A" ipa_cc="N/A" ipa_cname="N/A"
    local ipa_tz="N/A" ipa_lat="N/A" ipa_lon="N/A" ipa_proxy="N/A" ipa_host="N/A" ipa_mob="N/A"
    if line=$(jq_fields "$tmp_dir/ip_api.json" '[
        .status, .as, (.org // .isp), .city, .countryCode, .country,
        .timezone, .lat, .lon, .proxy, .hosting, .mobile
    ]'); then
        IFS="$US" read -r ipa_status ipa_as ipa_org ipa_city ipa_cc ipa_cname ipa_tz ipa_lat ipa_lon ipa_proxy ipa_host ipa_mob <<<"$line" || true
    fi

    local raw_asn
    raw_asn=$(pick_first "$mm_asn" "$m2_asn" "$rp_asn" "$inf_asn" "${ipa_as%% *}")
    [[ "$raw_asn" != "N/A" ]] && raw_asn="AS${raw_asn#AS}"

    R[asn]="$raw_asn"
    R[org]=$(pick_first "$mm_org" "$m2_org" "$rp_org" "$inf_org" "$ipa_org")
    R[city]=$(pick_first "$mm_city" "$m2_city" "$inf_city" "$ipa_city")
    R[postal]=$(pick_first "$mm_postal" "$m2_postal" "$inf_postal")
    R[cc]=$(pick_first "$mm_cc" "$m2_cc" "$ipa_cc" "$inf_cc")
    R[cname]=$(pick_first "$mm_cname" "$m2_cname" "$ipa_cname")
    R[reg_cc]=$(pick_first "$rp_regcc" "$m2_regcc" "${R[cc]}")
    R[tz]=$(pick_first "$mm_tz" "$m2_tz" "$ipa_tz")

    if [[ "$inf_loc" != "N/A" ]]; then
        R[coords]="${inf_loc/,/, }"
    elif [[ "$ipa_lat" != "N/A" && "$ipa_lon" != "N/A" ]]; then
        R[coords]="${ipa_lat}, ${ipa_lon}"
    else
        R[coords]="N/A"
    fi

    local ptr=""
    [[ -s "$tmp_dir/ptr.txt" ]] && ptr=$(<"$tmp_dir/ptr.txt")
    ptr="${ptr:-No PTR (Missing rDNS)}"
    [[ "$MASK_IP" == true ]] && ptr=$(mask_ptr_record "$ptr")
    R[ptr]="$ptr"

    # ipregistry
    local reg_ut="N/A" reg_ct="N/A" reg_cc="N/A" reg_prx="N/A" reg_vpn="N/A" reg_tor="N/A" reg_cld="N/A" reg_abu="N/A" reg_atk="N/A" reg_score="N/A"
    if line=$(jq_fields "$tmp_dir/ipregistry.json" '[
        .connection.type, .company.type, .location.country.code,
        .security.is_proxy, .security.is_vpn, .security.is_tor,
        .security.is_cloud_provider, .security.is_abuser, .security.is_attacker,
        (if .security then
            ((if .security.is_tor or .security.is_tor_exit then 50 else 0 end)
            +(if .security.is_attacker then 50 else 0 end)
            +(if .security.is_abuser then 40 else 0 end)
            +(if .security.is_threat then 40 else 0 end)
            +(if .security.is_proxy then 30 else 0 end)
            +(if .security.is_vpn then 25 else 0 end)
            +(if .security.is_cloud_provider then 15 else 0 end))
            | if . > 100 then 100 else . end
         else null end)
    ]'); then
        IFS="$US" read -r reg_ut reg_ct reg_cc reg_prx reg_vpn reg_tor reg_cld reg_abu reg_atk reg_score <<<"$line" || true
    fi

    # ipapi.is
    local api_ut="N/A" api_ct="N/A" api_cc="N/A" api_prx="N/A" api_vpn="N/A" api_tor="N/A" api_dc="N/A" api_abu="N/A" api_bot="N/A" api_raw="N/A"
    if line=$(jq_fields "$tmp_dir/ipapi_is.json" '[
        .asn.type, .company.type, .location.country_code,
        .is_proxy, .is_vpn, .is_tor, .is_datacenter, .is_abuser, .is_crawler,
        (.company.abuser_score // .asn.abuser_score)
    ]'); then
        IFS="$US" read -r api_ut api_ct api_cc api_prx api_vpn api_tor api_dc api_abu api_bot api_raw <<<"$line" || true
    fi

    # IP2Location
    local i2l_ut="N/A" i2l_ct="N/A" i2l_cc="N/A" i2l_prx="N/A" i2l_vpn="N/A" i2l_tor="N/A" i2l_spm="N/A" i2l_scn="N/A" i2l_score="N/A"
    if line=$(jq_fields "$tmp_dir/ip2location.json" '[
        .usage_type, .as_info.as_usage_type, .country_code,
        .is_proxy, .proxy.is_vpn, .proxy.is_tor,
        .proxy.is_spammer, .proxy.is_scanner, .fraud_score
    ]'); then
        IFS="$US" read -r i2l_ut i2l_ct i2l_cc i2l_prx i2l_vpn i2l_tor i2l_spm i2l_scn i2l_score <<<"$line" || true
    fi
    if [[ -s "$tmp_dir/ip2loc_direct.json" ]]; then
        local i2d_cc="N/A" i2d_prx="N/A"
        if line=$(jq_fields "$tmp_dir/ip2loc_direct.json" '[.country_code, .is_proxy]'); then
            IFS="$US" read -r i2d_cc i2d_prx <<<"$line" || true
            [[ "$i2l_cc" == "N/A" ]] && i2l_cc="$i2d_cc"
            [[ "$i2l_prx" == "N/A" ]] && i2l_prx="$i2d_prx"
            [[ "$i2l_ut" == "N/A" && "$i2d_prx" == "true" ]] && i2l_ut="hosting"
        fi
    fi

    # ipdata.co
    local ipd_ut="N/A" ipd_ct="N/A" ipd_cc="N/A" ipd_prx="N/A" ipd_vpn="N/A" ipd_tor="N/A" ipd_dc="N/A" ipd_abu="N/A" ipd_thr="N/A" ipd_score="N/A"
    if line=$(jq_fields "$tmp_dir/ipdata.json" '[
        .asn.type, .company.type, .country_code,
        .threat.is_proxy, .threat.is_vpn, .threat.is_tor,
        .threat.is_datacenter, .threat.is_known_abuser, .threat.is_threat,
        (if .threat then
            ((if .threat.is_tor then 50 else 0 end)
            +(if .threat.is_known_attacker then 50 else 0 end)
            +(if .threat.is_known_abuser then 40 else 0 end)
            +(if .threat.is_threat then 40 else 0 end)
            +(if .threat.is_proxy then 30 else 0 end)
            +(if .threat.is_vpn then 25 else 0 end)
            +(if .threat.is_datacenter then 15 else 0 end))
            | if . > 100 then 100 else . end
         else null end)
    ]'); then
        IFS="$US" read -r ipd_ut ipd_ct ipd_cc ipd_prx ipd_vpn ipd_tor ipd_dc ipd_abu ipd_thr ipd_score <<<"$line" || true
    fi
    [[ "$ipd_ut" == "N/A" && "$ipd_dc" == "true" ]] && ipd_ut="hosting"

    # ipquery.io
    local ipq_isp="N/A" ipq_cc="N/A" ipq_prx="N/A" ipq_vpn="N/A" ipq_tor="N/A" ipq_dc="N/A" ipq_mob="N/A" ipq_score="N/A"
    if line=$(jq_fields "$tmp_dir/ipquery.json" '[
        .isp.isp, .location.country_code,
        .risk.is_proxy, .risk.is_vpn, .risk.is_tor,
        .risk.is_datacenter, .risk.is_mobile, .risk.risk_score
    ]'); then
        IFS="$US" read -r ipq_isp ipq_cc ipq_prx ipq_vpn ipq_tor ipq_dc ipq_mob ipq_score <<<"$line" || true
    fi

    # ProxyCheck.io
    local pck_type="N/A" pck_cc="N/A" pck_prx="N/A" pck_risk="N/A"
    if [[ -s "$tmp_dir/proxycheck.json" ]]; then
        line=$(jq -r --arg ip "$target_ip" '
            .[$ip] | if . then
                [.type, .isocode, .proxy, .risk]
                | map(if . == null or . == "" then "N/A" else (tostring | gsub("[\r\n\u001f]"; " ")) end)
                | join("\u001f")
            else empty end
        ' "$tmp_dir/proxycheck.json" 2>/dev/null || true)
        [[ -n "$line" ]] && { IFS="$US" read -r pck_type pck_cc pck_prx pck_risk <<<"$line" || true; }
    fi

    # Scamalytics (JSON + full HTML fallback)
    local scm_score="N/A" scm_cc="N/A" scm_prx="N/A" scm_vpn="N/A" scm_tor="N/A" scm_dc="N/A" scm_bl="N/A" scm_bot="N/A"
    if line=$(jq_fields "$tmp_dir/scamalytics.json" '[
        .scamalytics.scamalytics_score,
        (.external_datasources.maxmind_geolite2.ip_country_code // .external_datasources.dbip.ip_country_code // .scamalytics.ip_country_code),
        .scamalytics.scamalytics_proxy.is_public_proxy,
        .scamalytics.scamalytics_proxy.is_vpn,
        .scamalytics.scamalytics_proxy.is_tor_exit_node,
        .scamalytics.scamalytics_proxy.is_datacenter,
        .scamalytics.scamalytics_proxy.is_blacklisted_external,
        .scamalytics.scamalytics_proxy.is_google
    ]'); then
        IFS="$US" read -r scm_score scm_cc scm_prx scm_vpn scm_tor scm_dc scm_bl scm_bot <<<"$line" || true
    fi
    if [[ -s "$tmp_dir/scamalytics.html" ]]; then
        local html_flat parsed_sc parsed_cc
        html_flat=$(tr '\n' ' ' < "$tmp_dir/scamalytics.html")
        if [[ "$scm_score" == "N/A" ]]; then
            parsed_sc=$(sed -n 's/.*"score":"\([0-9]*\)".*/\1/p' <<<"$html_flat")
            [[ -z "$parsed_sc" ]] && parsed_sc=$(grep -i "Fraud Score:" "$tmp_dir/scamalytics.html" 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
            [[ -n "$parsed_sc" ]] && scm_score="$parsed_sc"
        fi
        if [[ "$scm_cc" == "N/A" ]]; then
            parsed_cc=$(sed -n 's/.*Country Code<\/th>[[:space:]]*<td>\([A-Z][A-Z]\)<\/td>.*/\1/p' <<<"$html_flat")
            [[ -n "$parsed_cc" ]] && scm_cc="$parsed_cc"
        fi
        [[ "$scm_prx" == "N/A" ]] && scm_prx=$(parse_scam_html_yn "$html_flat" "Public Proxy")
        [[ "$scm_vpn" == "N/A" ]] && scm_vpn=$(parse_scam_html_yn "$html_flat" "Anonymizing VPN")
        [[ "$scm_tor" == "N/A" ]] && scm_tor=$(parse_scam_html_yn "$html_flat" "Tor Exit Node")
        [[ "$scm_dc"  == "N/A" ]] && scm_dc=$(parse_scam_html_yn "$html_flat" "Server")
        [[ "$scm_bot" == "N/A" ]] && scm_bot=$(parse_scam_html_yn "$html_flat" "Search Engine Robot")
    fi

    # AbuseIPDB
    local abu_ut="N/A" abu_score="N/A"
    if line=$(jq_fields "$tmp_dir/abuseipdb.json" '[.data.usageType, .data.abuseConfidenceScore]'); then
        IFS="$US" read -r abu_ut abu_score <<<"$line" || true
    fi

    # IPQualityScore
    local pqs_cc="N/A" pqs_prx="N/A" pqs_vpn="N/A" pqs_tor="N/A" pqs_abu="N/A" pqs_bot="N/A" pqs_score="N/A"
    if line=$(jq_fields "$tmp_dir/ipqs.json" '[
        .country_code, .proxy, .vpn, .tor, .recent_abuse, .bot_status, .fraud_score
    ]'); then
        IFS="$US" read -r pqs_cc pqs_prx pqs_vpn pqs_tor pqs_abu pqs_bot pqs_score <<<"$line" || true
    fi

    # DB-IP
    local dbip_ut="N/A" dbip_thr="N/A" dbip_score="N/A"
    if line=$(jq_fields "$tmp_dir/dbip.json" '[(.usageType // .connectionType), .threatLevel]'); then
        IFS="$US" read -r dbip_ut dbip_thr <<<"$line" || true
    fi
    case "${dbip_thr,,}" in
        low)    dbip_score="0" ;;
        medium) dbip_score="50" ;;
        high)   dbip_score="100" ;;
    esac

    # IP Type Matrix (12 real DBs)
    R[t_inf_u]="$inf_utype"; R[t_inf_c]="$inf_ctype"
    R[t_reg_u]="$reg_ut";    R[t_reg_c]="$reg_ct"
    R[t_api_u]="$api_ut";    R[t_api_c]="$api_ct"
    R[t_i2l_u]="$i2l_ut";    R[t_i2l_c]="$i2l_ct"
    R[t_ipd_u]="$ipd_ut";    R[t_ipd_c]="$ipd_ct"
    R[t_dbp_u]="$dbip_ut";   R[t_dbp_c]="N/A"
    R[t_max_u]="$mm_utype"
    R[t_abu_u]="$abu_ut"
    R[t_pck_u]="$pck_type"

    if [[ "$ipa_status" == "success" ]]; then
        if [[ "$ipa_host" == "true" ]]; then R[t_ipa_u]="hosting"
        elif [[ "$ipa_mob" == "true" ]]; then R[t_ipa_u]="mobile"
        else R[t_ipa_u]="isp"; fi
    else
        R[t_ipa_u]="N/A"
    fi

    if [[ "$ipq_dc" == "true" ]]; then R[t_ipq_u]="hosting"
    elif [[ "$ipq_mob" == "true" ]]; then R[t_ipq_u]="mobile"
    elif [[ "$ipq_isp" != "N/A" ]]; then R[t_ipq_u]="isp"
    else R[t_ipq_u]="N/A"; fi

    case "$scm_dc" in
        true|Yes) R[t_scm_u]="hosting" ;;
        false|No) R[t_scm_u]="isp" ;;
        *)        R[t_scm_u]="N/A" ;;
    esac

    # Risk Scores
    R[sc_scam]="$scm_score"
    R[sc_ipqs]="$pqs_score"
    R[sc_ipq]="$ipq_score"
    R[sc_i2l]="$i2l_score"
    R[sc_abuse]="$abu_score"
    R[sc_pcheck]="$pck_risk"
    R[sc_ipreg]="$reg_score"
    R[sc_ipdata]="$ipd_score"
    R[sc_dbip]="$dbip_score"

    R[sc_ipapi_pct]="N/A"
    R[sc_ipapi_lvl]="Low"
    if [[ "$api_raw" != "N/A" ]]; then
        local first_tok="${api_raw%% *}"
        if [[ "$first_tok" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            R[sc_ipapi_pct]=$(awk -v v="$first_tok" 'BEGIN { printf "%.2f", v * 100 }')
            local lvl
            lvl=$(grep -oE '\([A-Za-z ]+\)' <<<"$api_raw" | tr -d '() ' || true)
            [[ -n "$lvl" ]] && R[sc_ipapi_lvl]="$lvl"
        fi
    fi

    # Risk Factors Matrix (9 accurate sources)
    R[f_c_i2l]="$i2l_cc"; R[f_c_api]="$api_cc"; R[f_c_reg]="$reg_cc"; R[f_c_ipq]="$ipq_cc"
    R[f_c_scm]="$scm_cc"; R[f_c_ipd]="$ipd_cc"; R[f_c_pck]="$pck_cc"; R[f_c_ipa]="$ipa_cc"; R[f_c_pqs]="$pqs_cc"

    R[f_p_i2l]="$i2l_prx"; R[f_p_api]="$api_prx"; R[f_p_reg]="$reg_prx"; R[f_p_ipq]="$ipq_prx"
    R[f_p_scm]="$scm_prx"; R[f_p_ipd]="$ipd_prx"; R[f_p_pck]="$pck_prx"; R[f_p_ipa]="$ipa_proxy"; R[f_p_pqs]="$pqs_prx"

    local pck_vpn="N/A" pck_tor="N/A" pck_srv="N/A"
    if [[ "$pck_type" != "N/A" || "$pck_prx" != "N/A" ]]; then
        pck_vpn="No"; [[ "${pck_type^^}" == "VPN" ]] && pck_vpn="Yes"
        pck_tor="No"; [[ "${pck_type^^}" == "TOR" ]] && pck_tor="Yes"
        pck_srv="No"; [[ "${pck_type,,}" == *"hosting"* || "${pck_type,,}" == *"datacenter"* ]] && pck_srv="Yes"
    fi

    local i2l_srv="N/A"
    if [[ "$i2l_ut" != "N/A" ]]; then
        i2l_srv="No"; [[ "${i2l_ut^^}" =~ (DCH|SES|CDN|HOSTING) ]] && i2l_srv="Yes"
    fi

    R[f_v_i2l]="$i2l_vpn"; R[f_v_api]="$api_vpn"; R[f_v_reg]="$reg_vpn"; R[f_v_ipq]="$ipq_vpn"
    R[f_v_scm]="$scm_vpn"; R[f_v_ipd]="$ipd_vpn"; R[f_v_pck]="$pck_vpn"; R[f_v_ipa]="N/A"; R[f_v_pqs]="$pqs_vpn"

    R[f_r_i2l]="$i2l_tor"; R[f_r_api]="$api_tor"; R[f_r_reg]="$reg_tor"; R[f_r_ipq]="$ipq_tor"
    R[f_r_scm]="$scm_tor"; R[f_r_ipd]="$ipd_tor"; R[f_r_pck]="$pck_tor"; R[f_r_ipa]="N/A"; R[f_r_pqs]="$pqs_tor"

    R[f_s_i2l]="$i2l_srv"; R[f_s_api]="$api_dc";  R[f_s_reg]="$reg_cld"; R[f_s_ipq]="$ipq_dc"
    R[f_s_scm]="$scm_dc";  R[f_s_ipd]="$ipd_dc";  R[f_s_pck]="$pck_srv"; R[f_s_ipa]="$ipa_host"; R[f_s_pqs]="N/A"

    R[f_a_i2l]="$i2l_spm"; R[f_a_api]="$api_abu"; R[f_a_reg]="$reg_abu"; R[f_a_ipq]="N/A"
    R[f_a_scm]="$scm_bl";  R[f_a_ipd]="$ipd_abu"; R[f_a_pck]="N/A";      R[f_a_ipa]="N/A"; R[f_a_pqs]="$pqs_abu"

    R[f_b_i2l]="$i2l_scn"; R[f_b_api]="$api_bot"; R[f_b_reg]="$reg_atk"; R[f_b_ipq]="N/A"
    R[f_b_scm]="$scm_bot"; R[f_b_ipd]="$ipd_thr"; R[f_b_pck]="N/A";      R[f_b_ipa]="N/A"; R[f_b_pqs]="$pqs_bot"
}

# ==============================================================================
# RENDERERS (TEXT & JSON)
# ==============================================================================
render_score_if_int() {
    local label="$1" raw="$2" med="$3" high="$4" suffix="${5:-/100}"
    is_uint "$raw" || return 0
    local lvl="Low"
    ((raw >= med)) && lvl="Medium"
    ((raw >= high)) && lvl="High"
    draw_score_bar "$label" "$raw" "${raw}${suffix}" "$lvl"
}

render_text_report() {
    local ipv_label="$1" disp_ip="$2" target_ip="$3" is_local="$4" tmp_dir="$5"

    # --- Pre-compute Executive Summary for Header Box ---
    local cnt_host=0 cnt_isp=0 cnt_biz=0 k cls
    for k in t_inf_u t_reg_u t_api_u t_i2l_u t_ipd_u t_dbp_u t_max_u t_abu_u t_pck_u t_ipa_u t_ipq_u t_scm_u; do
        cls=$(classify_ip_type "${R[$k]}")
        case "$cls" in
            Hosting)  cnt_host=$((cnt_host + 1)) ;;
            ISP)      cnt_isp=$((cnt_isp + 1)) ;;
            Business) cnt_biz=$((cnt_biz + 1)) ;;
        esac
    done
    local cnt_known=$((cnt_host + cnt_isp + cnt_biz))
    local sum_type_plain="Type N/A" sum_type_styled="${C_DIM}Type N/A${C_RESET}"
    if ((cnt_known > 0)); then
        if ((cnt_isp >= cnt_host && cnt_isp >= cnt_biz)); then
            sum_type_plain="ISP (${cnt_isp}/${cnt_known})"
            sum_type_styled="${C_GREEN}${sum_type_plain}${C_RESET}"
        elif ((cnt_host >= cnt_biz)); then
            sum_type_plain="Hosting (${cnt_host}/${cnt_known})"
            sum_type_styled="${C_RED}${sum_type_plain}${C_RESET}"
        else
            sum_type_plain="Business (${cnt_biz}/${cnt_known})"
            sum_type_styled="${C_YELLOW}${sum_type_plain}${C_RESET}"
        fi
    fi

    local sc_sum=0 sc_cnt=0 sv
    for k in sc_scam sc_ipqs sc_ipq sc_i2l sc_abuse sc_pcheck sc_ipreg sc_ipdata sc_dbip; do
        sv="${R[$k]}"
        if is_uint "$sv"; then
            sc_sum=$((sc_sum + sv))
            sc_cnt=$((sc_cnt + 1))
        fi
    done
    local sum_risk_plain="Risk N/A" sum_risk_styled="${C_DIM}Risk N/A${C_RESET}"
    if ((sc_cnt > 0)); then
        local sc_avg=$((sc_sum / sc_cnt))
        sum_risk_plain="Risk ${sc_avg}/100"
        if ((sc_avg >= 60)); then
            sum_risk_styled="${C_RED}${sum_risk_plain}${C_RESET}"
        elif ((sc_avg >= 25)); then
            sum_risk_styled="${C_YELLOW}${sum_risk_plain}${C_RESET}"
        else
            sum_risk_styled="${C_GREEN}${sum_risk_plain}${C_RESET}"
        fi
    fi

    local rbl_total
    [[ "$target_ip" == *":"* ]] && rbl_total=${#RBL_LIST_V6[@]} || rbl_total=${#RBL_LIST_V4[@]}
    local listed_names=() skipped_names=() f
    for f in "$tmp_dir/rbl_listed/"*; do [[ -f "$f" ]] && listed_names+=("$(<"$f")"); done
    for f in "$tmp_dir/rbl_skipped/"*; do [[ -f "$f" ]] && skipped_names+=("$(basename "$f")"); done
    local listed_count=${#listed_names[@]}
    local skipped_count=${#skipped_names[@]}
    local checked_count=$((rbl_total - skipped_count))
    local clean_count=$((checked_count - listed_count))

    local sum_rbl_plain sum_rbl_styled
    if ((listed_count == 0)); then
        sum_rbl_plain="DNSBL Clean"
        sum_rbl_styled="${C_GREEN}DNSBL Clean${C_RESET}"
    else
        sum_rbl_plain="DNSBL ${listed_count}/${checked_count}"
        sum_rbl_styled="${C_RED}${sum_rbl_plain}${C_RESET}"
    fi

    # --- Header Card ---
    local right_ip_ascii="$disp_ip"
    local right_ip_styled="${C_BOLD}${disp_ip}${C_RESET}"
    if [[ "$MASK_IP" == true ]]; then
        right_ip_ascii="${disp_ip}  [MASK]"
        right_ip_styled="${C_BOLD}${disp_ip}${C_RESET}  ${C_YELLOW}[MASK]${C_RESET}"
    fi

    local title_txt="${ipv_label} Diagnostics Report"
    ((${#right_ip_ascii} > 34)) && title_txt="${ipv_label} Report"
    local l1_ascii=" IPQUALITY   ${title_txt}"
    local l1_styled="${C_BADGE} IPQUALITY ${C_RESET}  ${C_BOLD}${title_txt}${C_RESET}"

    local l2_right_ascii="${sum_type_plain} . ${sum_risk_plain} . ${sum_rbl_plain}"
    local l2_right_styled="${sum_type_styled} ${C_DIM}·${C_RESET} ${sum_risk_styled} ${C_DIM}·${C_RESET} ${sum_rbl_styled}"

    printf '\n %s%s%s\n' "$C_BAR" "$BOX_TOP" "$C_RESET"
    print_box_line "$l1_ascii" "$l1_styled" "$right_ip_ascii" "$right_ip_styled"
    print_box_line "$REPORT_TIME" "${C_DIM}${REPORT_TIME}${C_RESET}" "$l2_right_ascii" "$l2_right_styled"
    printf ' %s%s%s\n' "$C_BAR" "$BOX_BOT" "$C_RESET"

    # --- I. Basic Information ---
    print_section "I. Basic Information (MaxMind / RIPE / IPinfo)"
    printf ' %s%-18s%s%s%s%s (%s)\n' "$C_CYAN" "IP Address:" "$C_RESET" "$C_BOLD" "$disp_ip" "$C_RESET" "$ipv_label"
    printf ' %s%-18s%s%s\n' "$C_CYAN" "ASN:" "$C_RESET" "${R[asn]}"
    printf ' %s%-18s%s%s\n' "$C_CYAN" "Organization:" "$C_RESET" "${R[org]}"
    local postal_part=""
    [[ "${R[postal]}" != "N/A" ]] && postal_part=", ${R[postal]}"
    printf ' %s%-18s%s%s%s, %s [%s]\n' "$C_CYAN" "Location:" "$C_RESET" "${R[city]}" "$postal_part" "${R[cname]}" "${R[cc]}"
    printf ' %s%-18s%s[%s]\n' "$C_CYAN" "Registered In:" "$C_RESET" "${R[reg_cc]}"
    printf ' %s%-18s%s%s\n' "$C_CYAN" "Time Zone:" "$C_RESET" "${R[tz]}"
    printf ' %s%-18s%s%s\n' "$C_CYAN" "Coordinates:" "$C_RESET" "${R[coords]}"
    if [[ "${R[ptr]}" == "No PTR"* ]]; then
        printf ' %s%-18s%s%s%s%s\n' "$C_CYAN" "PTR (rDNS):" "$C_RESET" "$C_YELLOW" "${R[ptr]}" "$C_RESET"
    else
        printf ' %s%-18s%s%s%s%s\n' "$C_CYAN" "PTR (rDNS):" "$C_RESET" "$C_GREEN" "${R[ptr]}" "$C_RESET"
    fi

    # --- II. IP Type (12 Databases) ---
    print_section "II. IP Type (12 Databases)"
    printf ' %s%-11s%s%-11s%-11s%-11s%-11s%-11s%-11s\n' "$C_CYAN" "Database:" "$C_RESET" \
        "IPinfo" "ipregistry" "ipapi.is" "IP2Loc" "ipdata.co" "DB-IP"
    printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Usage:" "$C_RESET" \
        "$(format_type_badge "${R[t_inf_u]}")" "$(format_type_badge "${R[t_reg_u]}")" "$(format_type_badge "${R[t_api_u]}")" \
        "$(format_type_badge "${R[t_i2l_u]}")" "$(format_type_badge "${R[t_ipd_u]}")" "$(format_type_badge "${R[t_dbp_u]}")"
    printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Company:" "$C_RESET" \
        "$(format_type_badge "${R[t_inf_c]}")" "$(format_type_badge "${R[t_reg_c]}")" "$(format_type_badge "${R[t_api_c]}")" \
        "$(format_type_badge "${R[t_i2l_c]}")" "$(format_type_badge "${R[t_ipd_c]}")" "$(format_type_badge "${R[t_dbp_c]}")"
    printf '\n'
    printf ' %s%-11s%s%-11s%-11s%-11s%-11s%-11s%-11s\n' "$C_CYAN" "Database:" "$C_RESET" \
        "MaxMind" "AbuseIPDB" "ProxyCheck" "ip-api.com" "ipquery.io" "Scamalytics"
    printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Usage:" "$C_RESET" \
        "$(format_type_badge "${R[t_max_u]}")" "$(format_type_badge "${R[t_abu_u]}")" "$(format_type_badge "${R[t_pck_u]}")" \
        "$(format_type_badge "${R[t_ipa_u]}")" "$(format_type_badge "${R[t_ipq_u]}")" "$(format_type_badge "${R[t_scm_u]}")"

    # --- III. Risk Score (10 Engines) ---
    print_section "III. Risk Score (10 Engines)"
    printf ' %s%-15s%s%s■ Low (<25)%s   %s■ Medium (25-59)%s   %s■ High (60+)%s\n' \
        "$C_CYAN" "Scale:" "$C_RESET" "$C_GREEN" "$C_RESET" "$C_YELLOW" "$C_RESET" "$C_RED" "$C_RESET"

    render_score_if_int "Scamalytics" "${R[sc_scam]}" 25 60
    if is_uint "${R[sc_ipqs]}"; then
        local lvl="Low"
        ((R[sc_ipqs] >= 50)) && lvl="Medium"
        ((R[sc_ipqs] >= 75)) && lvl="Risky"
        ((R[sc_ipqs] >= 85)) && lvl="High"
        draw_score_bar "IPQualityScore" "${R[sc_ipqs]}" "${R[sc_ipqs]}/100" "$lvl"
    fi
    render_score_if_int "ipquery.io"    "${R[sc_ipq]}"    25 65
    render_score_if_int "IP2Location"   "${R[sc_i2l]}"    25 65
    render_score_if_int "AbuseIPDB"     "${R[sc_abuse]}"  25 65
    render_score_if_int "ProxyCheck.io" "${R[sc_pcheck]}" 33 66
    if [[ "${R[sc_ipapi_pct]}" != "N/A" ]]; then
        local bar_num
        bar_num=$(awk -v p="${R[sc_ipapi_pct]}" 'BEGIN { print int(p * 15) }')
        draw_score_bar "ipapi.is" "$bar_num" "${R[sc_ipapi_pct]}%" "${R[sc_ipapi_lvl]}"
    fi
    render_score_if_int "ipregistry.co" "${R[sc_ipreg]}"  25 60
    render_score_if_int "ipdata.co"     "${R[sc_ipdata]}" 25 60
    render_score_if_int "DB-IP"         "${R[sc_dbip]}"   50 100 "%"

    # --- IV. Security & Risk Factors (9 Sources, 8-col aligned grid) ---
    print_section "IV. Security & Risk Factors (9 Sources)"
    printf ' %s%-8s%s%-8s%-8s%-8s%-8s%-8s%-8s%-8s%-8s%s\n' "$C_CYAN" "Factor" "$C_RESET" \
        "IP2Loc" "ipapi" "ipreg" "ipqry" "Scamal" "ipdata" "PCheck" "ip-api" "IPQS"

    printf ' %s%-8s%s%s%s%s%s%s%s%s%s%s\n' "$C_CYAN" "Country" "$C_RESET" \
        "$(fmt_reg "${R[f_c_i2l]}")" "$(fmt_reg "${R[f_c_api]}")" "$(fmt_reg "${R[f_c_reg]}")" \
        "$(fmt_reg "${R[f_c_ipq]}")" "$(fmt_reg "${R[f_c_scm]}")" "$(fmt_reg "${R[f_c_ipd]}")" \
        "$(fmt_reg "${R[f_c_pck]}")" "$(fmt_reg "${R[f_c_ipa]}")" "$(fmt_reg "${R[f_c_pqs]}")"

    local row_spec row_lbl row_key
    for row_spec in "Proxy|p" "VPN|v" "Tor|r" "Server|s" "Abuser|a" "Robot|b"; do
        IFS='|' read -r row_lbl row_key <<<"$row_spec"
        printf ' %s%-8s%s%s%s%s%s%s%s%s%s%s\n' "$C_CYAN" "$row_lbl" "$C_RESET" \
            "$(fmt_bool "${R[f_${row_key}_i2l]}")" "$(fmt_bool "${R[f_${row_key}_api]}")" "$(fmt_bool "${R[f_${row_key}_reg]}")" \
            "$(fmt_bool "${R[f_${row_key}_ipq]}")" "$(fmt_bool "${R[f_${row_key}_scm]}")" "$(fmt_bool "${R[f_${row_key}_ipd]}")" \
            "$(fmt_bool "${R[f_${row_key}_pck]}")" "$(fmt_bool "${R[f_${row_key}_ipa]}")" "$(fmt_bool "${R[f_${row_key}_pqs]}")"
    done

    # --- V & VI. Streaming, AI & CDN (local IP only, unless --no-stream) ---
    if ((is_local == 1)) && [[ "$SKIP_STREAM" == false ]]; then
        print_section "V. Streaming, AI & Web Accessibility (${ipv_label})"

        local s_tt="" r_tt="" t_tt="" s_dp="" r_dp="" t_dp="" s_nf="" r_nf="" t_nf=""
        local s_yt="" r_yt="" t_yt="" s_sp="" r_sp="" t_sp="" s_tw="" r_tw="" t_tw=""
        IFS='|' read -r s_tt r_tt t_tt <<<"$(cat "$tmp_dir/srv_tiktok" 2>/dev/null || true)"
        IFS='|' read -r s_dp r_dp t_dp <<<"$(cat "$tmp_dir/srv_disney" 2>/dev/null || true)"
        IFS='|' read -r s_nf r_nf t_nf <<<"$(cat "$tmp_dir/srv_netflix" 2>/dev/null || true)"
        IFS='|' read -r s_yt r_yt t_yt <<<"$(cat "$tmp_dir/srv_youtube" 2>/dev/null || true)"
        IFS='|' read -r s_sp r_sp t_sp <<<"$(cat "$tmp_dir/srv_spotify" 2>/dev/null || true)"
        IFS='|' read -r s_tw r_tw t_tw <<<"$(cat "$tmp_dir/srv_twitch" 2>/dev/null || true)"

        printf ' %s%-11s%s%-11s%-11s%-11s%-11s%-11s%-11s\n' "$C_CYAN" "Streaming:" "$C_RESET" \
            "TikTok" "Disney+" "Netflix" "YouTube" "Spotify" "Twitch"
        printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Status:" "$C_RESET" \
            "$(fmt_srv_status "$s_tt")" "$(fmt_srv_status "$s_dp")" "$(fmt_srv_status "$s_nf")" \
            "$(fmt_srv_status "$s_yt")" "$(fmt_srv_status "$s_sp")" "$(fmt_srv_status "$s_tw")"
        printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Region:" "$C_RESET" \
            "$(fmt_srv_region "$r_tt")" "$(fmt_srv_region "$r_dp")" "$(fmt_srv_region "$r_nf")" \
            "$(fmt_srv_region "$r_yt")" "$(fmt_srv_region "$r_sp")" "$(fmt_srv_region "$r_tw")"
        printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Type:" "$C_RESET" \
            "$(fmt_srv_type "$t_tt")" "$(fmt_srv_type "$t_dp")" "$(fmt_srv_type "$t_nf")" \
            "$(fmt_srv_type "$t_yt")" "$(fmt_srv_type "$t_sp")" "$(fmt_srv_type "$t_tw")"

        printf '\n'
        local s_oa="" r_oa="" t_oa="" s_gm="" r_gm="" t_gm="" s_cl="" r_cl="" t_cl=""
        local s_gk="" r_gk="" t_gk="" s_cf="" r_cf="" t_cf="" s_gs="" r_gs="" t_gs=""
        IFS='|' read -r s_oa r_oa t_oa <<<"$(cat "$tmp_dir/ai_chatgpt" 2>/dev/null || true)"
        IFS='|' read -r s_gm r_gm t_gm <<<"$(cat "$tmp_dir/ai_gemini" 2>/dev/null || true)"
        IFS='|' read -r s_cl r_cl t_cl <<<"$(cat "$tmp_dir/ai_claude" 2>/dev/null || true)"
        IFS='|' read -r s_gk r_gk t_gk <<<"$(cat "$tmp_dir/ai_grok" 2>/dev/null || true)"
        IFS='|' read -r s_cf r_cf t_cf <<<"$(cat "$tmp_dir/cdn_cf" 2>/dev/null || true)"
        IFS='|' read -r s_gs r_gs t_gs <<<"$(cat "$tmp_dir/cdn_google" 2>/dev/null || true)"

        printf ' %s%-11s%s%-11s%-11s%-11s%-11s%-11s%-11s\n' "$C_CYAN" "AI / Web:" "$C_RESET" \
            "ChatGPT" "Gemini" "Claude" "xAI Grok" "Cloudflare" "Google"
        printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Status:" "$C_RESET" \
            "$(fmt_srv_status "$s_oa")" "$(fmt_srv_status "$s_gm")" "$(fmt_srv_status "$s_cl")" \
            "$(fmt_srv_status "$s_gk")" "$(fmt_srv_status "$s_cf")" "$(fmt_srv_status "$s_gs")"
        printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Region:" "$C_RESET" \
            "$(fmt_srv_region "$r_oa")" "$(fmt_srv_region "$r_gm")" "$(fmt_srv_region "$r_cl")" \
            "$(fmt_srv_region "$r_gk")" "$(fmt_srv_region "$r_cf")" "$(fmt_srv_region "$r_gs")"
        printf ' %s%-11s%s%s%s%s%s%s%s\n' "$C_CYAN" "Detail:" "$C_RESET" \
            "$(fmt_srv_type "$t_oa")" "$(fmt_srv_type "$t_gm")" "$(fmt_srv_type "$t_cl")" \
            "$(fmt_srv_type "$t_gk")" "$(fmt_srv_type "$t_cf")" "$(fmt_srv_type "$t_gs")"

        print_section "VI. CDN Edge Nodes (${ipv_label})"
        local cf_cc="-" cf_node="-" yt_cc="-" yt_node="-" nf_cc="-" nf_node="-" fs_cc="-" fs_node="-"
        IFS='|' read -r cf_cc cf_node <<<"$(cat "$tmp_dir/cdn_cloudflare" 2>/dev/null || echo '-|-')"
        IFS='|' read -r yt_cc yt_node <<<"$(cat "$tmp_dir/cdn_youtube" 2>/dev/null || echo '-|-')"
        IFS='|' read -r nf_cc nf_node <<<"$(cat "$tmp_dir/cdn_netflix" 2>/dev/null || echo '-|-')"
        IFS='|' read -r fs_cc fs_node <<<"$(cat "$tmp_dir/cdn_fastly" 2>/dev/null || echo '-|-')"

        printf ' %s%-18s%s[%s] %s\n' "$C_CYAN" "Cloudflare Edge:" "$C_RESET" "${cf_cc:--}" "${cf_node:--}"
        printf ' %s%-18s%s[%s] %s\n' "$C_CYAN" "YouTube (GGC):"   "$C_RESET" "${yt_cc:--}" "${yt_node:--}"
        printf ' %s%-18s%s[%s] %s\n' "$C_CYAN" "Netflix (OCA):"   "$C_RESET" "${nf_cc:--}" "${nf_node:--}"
        printf ' %s%-18s%s[%s] %s\n' "$C_CYAN" "Fastly POP:"      "$C_RESET" "${fs_cc:--}" "${fs_node:--}"
    fi

    # --- VII. Email Connectivity & DNSBL ---
    print_section "VII. Email Connectivity & DNSBL (${ipv_label})"
    if ((is_local == 1)) && [[ "$SKIP_MAIL" == false ]]; then
        local any_open=false any_rejected=false
        local m_line="" m_item m_name mst
        for m_item in "${MAIL_PROVIDERS[@]}"; do
            m_name="${m_item%%|*}"
            mst=$(cat "$tmp_dir/mail_${m_name}" 2>/dev/null || true)
            case "$mst" in
                Open)
                    any_open=true
                    m_line+="${m_name}:${C_GREEN}✔${C_RESET}  " ;;
                Rejected)
                    any_rejected=true
                    m_line+="${m_name}:${C_YELLOW}!${C_RESET}  " ;;
                NoIPv6|NoDNS)
                    m_line+="${m_name}:${C_DIM}-${C_RESET}  " ;;
                *)
                    m_line+="${m_name}:${C_RED}✘${C_RESET}  " ;;
            esac
        done

        if [[ "$any_open" == true ]]; then
            printf ' %s%-18s%s%s%sOpen (Outbound SMTP Allowed)%s\n' "$C_CYAN" "Local Port 25:" "$C_RESET" "$C_GREEN" "$C_BOLD" "$C_RESET"
        elif [[ "$any_rejected" == true ]]; then
            printf ' %s%-18s%s%s%sOpen (IP Rejected by MX: 421/554)%s\n' "$C_CYAN" "Local Port 25:" "$C_RESET" "$C_YELLOW" "$C_BOLD" "$C_RESET"
        else
            printf ' %s%-18s%s%s%sBlocked by ISP/Hosting%s\n' "$C_CYAN" "Local Port 25:" "$C_RESET" "$C_RED" "$C_BOLD" "$C_RESET"
        fi
        printf ' %s%-18s%s%s\n' "$C_CYAN" "MX Reachability:" "$C_RESET" "$m_line"
    fi

    if ((listed_count == 0)); then
        printf ' %s%-18s%s%s%sClean (%d/%d) · Blacklisted: 0%s' \
            "$C_CYAN" "DNSBL Status:" "$C_RESET" "$C_GREEN" "$C_BOLD" "$clean_count" "$checked_count" "$C_RESET"
    else
        printf ' %s%-18s%s%s%sListed in %d/%d: %s%s' \
            "$C_CYAN" "DNSBL Status:" "$C_RESET" "$C_RED" "$C_BOLD" "$listed_count" "$checked_count" "${listed_names[*]}" "$C_RESET"
    fi
    if ((skipped_count > 0)); then
        printf ' %s(skipped %s: public DNS blocked)%s' "$C_DIM" "${skipped_names[*]}" "$C_RESET"
    fi
    printf '\n'
}

render_json_report() {
    local ipv_label="$1" disp_ip="$2" target_ip="$3" is_local="$4" tmp_dir="$5" out_file="$6"

    local rbl_total
    [[ "$target_ip" == *":"* ]] && rbl_total=${#RBL_LIST_V6[@]} || rbl_total=${#RBL_LIST_V4[@]}

    local listed_json="[]" skipped_json="[]" f
    local listed_arr=() skipped_arr=()
    for f in "$tmp_dir/rbl_listed/"*; do [[ -f "$f" ]] && listed_arr+=("$(<"$f")"); done
    for f in "$tmp_dir/rbl_skipped/"*; do [[ -f "$f" ]] && skipped_arr+=("$(basename "$f")"); done
    ((${#listed_arr[@]} > 0)) && listed_json=$(printf '%s\n' "${listed_arr[@]}" | jq -R . | jq -s .)
    ((${#skipped_arr[@]} > 0)) && skipped_json=$(printf '%s\n' "${skipped_arr[@]}" | jq -R . | jq -s .)

    local mail_json="null"
    if ((is_local == 1)) && [[ "$SKIP_MAIL" == false ]]; then
        mail_json=$(
            local m_item m_name mst
            for m_item in "${MAIL_PROVIDERS[@]}"; do
                m_name="${m_item%%|*}"
                mst=$(cat "$tmp_dir/mail_${m_name}" 2>/dev/null || echo "Unknown")
                printf '%s\t%s\n' "$m_name" "$mst"
            done | jq -Rn '[inputs | split("\t") | {(.[0]): .[1]}] | add // {}'
        )
    fi

    local stream_json="null" cdn_json="null"
    if ((is_local == 1)) && [[ "$SKIP_STREAM" == false ]]; then
        stream_json=$(
            local entry key fname st reg tp
            for entry in \
                "tiktok|srv_tiktok" "disney|srv_disney" "netflix|srv_netflix" \
                "youtube|srv_youtube" "spotify|srv_spotify" "twitch|srv_twitch" \
                "chatgpt|ai_chatgpt" "gemini|ai_gemini" "claude|ai_claude" \
                "grok|ai_grok" "cloudflare|cdn_cf" "google|cdn_google"
            do
                IFS='|' read -r key fname <<<"$entry"
                IFS='|' read -r st reg tp <<<"$(cat "$tmp_dir/$fname" 2>/dev/null || true)"
                printf '%s\t%s\t%s\t%s\n' "$key" "${st:-N/A}" "${reg:-N/A}" "${tp:-N/A}"
            done | jq -Rn '
                def clean: if . == "" or . == "N/A" then null else . end;
                [inputs | split("\t") | {(.[0]): {status: (.[1] | clean), region: (.[2] | clean), type: (.[3] | clean)}}] | add // {}
            '
        )
        cdn_json=$(
            local entry key fname cc node
            for entry in \
                "cloudflare|cdn_cloudflare" "youtube|cdn_youtube" \
                "netflix|cdn_netflix" "fastly|cdn_fastly"
            do
                IFS='|' read -r key fname <<<"$entry"
                IFS='|' read -r cc node <<<"$(cat "$tmp_dir/$fname" 2>/dev/null || echo '-|-')"
                printf '%s\t%s\t%s\n' "$key" "${cc:--}" "${node:--}"
            done | jq -Rn '
                def clean: if . == "" or . == "-" or . == "N/A" then null else . end;
                [inputs | split("\t") | {(.[0]): {country: (.[1] | clean), node: (.[2] | clean)}}] | add // {}
            '
        )
    fi

    local ip_type_json
    ip_type_json=$(
        printf '%s\t%s\t%s\n' \
            "ipinfo"      "${R[t_inf_u]}" "${R[t_inf_c]}" \
            "ipregistry"  "${R[t_reg_u]}" "${R[t_reg_c]}" \
            "ipapi_is"    "${R[t_api_u]}" "${R[t_api_c]}" \
            "ip2location" "${R[t_i2l_u]}" "${R[t_i2l_c]}" \
            "ipdata"      "${R[t_ipd_u]}" "${R[t_ipd_c]}" \
            "dbip"        "${R[t_dbp_u]}" "${R[t_dbp_c]}" \
            "maxmind"     "${R[t_max_u]}" "N/A" \
            "abuseipdb"   "${R[t_abu_u]}" "N/A" \
            "proxycheck"  "${R[t_pck_u]}" "N/A" \
            "ip_api"      "${R[t_ipa_u]}" "N/A" \
            "ipquery"     "${R[t_ipq_u]}" "N/A" \
            "scamalytics" "${R[t_scm_u]}" "N/A" \
        | jq -Rn '
            def clean: if . == "" or . == "N/A" or . == "null" then null else . end;
            [inputs | split("\t") | {(.[0]): {usage: (.[1] | clean), company: (.[2] | clean)}}] | add // {}
        '
    )

    local factors_json
    factors_json=$(
        local src_list=("ip2location|i2l" "ipapi_is|api" "ipregistry|reg" "ipquery|ipq" "scamalytics|scm" "ipdata|ipd" "proxycheck|pck" "ip_api|ipa" "ipqualityscore|pqs")
        local item sname skey
        for item in "${src_list[@]}"; do
            IFS='|' read -r sname skey <<<"$item"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$sname" \
                "${R[f_c_${skey}]}" "${R[f_p_${skey}]}" "${R[f_v_${skey}]}" \
                "${R[f_r_${skey}]}" "${R[f_s_${skey}]}" "${R[f_a_${skey}]}" "${R[f_b_${skey}]}"
        done | jq -Rn '
            def str_or_null: if . == "" or . == "N/A" or . == "null" then null else . end;
            def bool_or_null:
                if . == "true" or . == "Yes" or . == "yes" or . == "1" then true
                elif . == "false" or . == "No" or . == "no" or . == "0" then false
                else null end;
            [inputs | split("\t") | {(.[0]): {
                country: (.[1] | str_or_null),
                proxy:   (.[2] | bool_or_null),
                vpn:     (.[3] | bool_or_null),
                tor:     (.[4] | bool_or_null),
                server:  (.[5] | bool_or_null),
                abuser:  (.[6] | bool_or_null),
                robot:   (.[7] | bool_or_null)
            }}] | add // {}
        '
    )

    jq -n \
        --arg stack "$ipv_label" \
        --arg ip "$disp_ip" \
        --argjson masked "$MASK_IP" \
        --arg asn "${R[asn]}" \
        --arg org "${R[org]}" \
        --arg city "${R[city]}" \
        --arg postal "${R[postal]}" \
        --arg country "${R[cname]}" \
        --arg country_code "${R[cc]}" \
        --arg registered_in "${R[reg_cc]}" \
        --arg timezone "${R[tz]}" \
        --arg coordinates "${R[coords]}" \
        --arg ptr "${R[ptr]}" \
        --argjson ip_type "$ip_type_json" \
        --arg sc_scam "${R[sc_scam]}" \
        --arg sc_ipqs "${R[sc_ipqs]}" \
        --arg sc_ipq "${R[sc_ipq]}" \
        --arg sc_i2l "${R[sc_i2l]}" \
        --arg sc_abuse "${R[sc_abuse]}" \
        --arg sc_pcheck "${R[sc_pcheck]}" \
        --arg sc_ipapi_pct "${R[sc_ipapi_pct]}" \
        --arg sc_ipapi_lvl "${R[sc_ipapi_lvl]}" \
        --arg sc_ipreg "${R[sc_ipreg]}" \
        --arg sc_ipdata "${R[sc_ipdata]}" \
        --arg sc_dbip "${R[sc_dbip]}" \
        --argjson risk_factors "$factors_json" \
        --argjson streaming_ai "$stream_json" \
        --argjson cdn_edge "$cdn_json" \
        --argjson rbl_total "$rbl_total" \
        --argjson rbl_listed "$listed_json" \
        --argjson rbl_skipped "$skipped_json" \
        --argjson mail "$mail_json" \
        '
        def str_or_null: if . == "" or . == "N/A" or . == "null" then null else . end;
        def num_or_null: if . == "" or . == "N/A" or . == "null" then null else (tonumber? // null) end;
        {
            stack: $stack,
            ip: $ip,
            masked: $masked,
            basic: {
                asn: ($asn | str_or_null),
                org: ($org | str_or_null),
                city: ($city | str_or_null),
                postal: ($postal | str_or_null),
                country: ($country | str_or_null),
                country_code: ($country_code | str_or_null),
                registered_in: ($registered_in | str_or_null),
                timezone: ($timezone | str_or_null),
                coordinates: ($coordinates | str_or_null),
                ptr: ($ptr | str_or_null)
            },
            ip_type: $ip_type,
            risk_scores: {
                scamalytics: ($sc_scam | num_or_null),
                ipqualityscore: ($sc_ipqs | num_or_null),
                ipquery: ($sc_ipq | num_or_null),
                ip2location: ($sc_i2l | num_or_null),
                abuseipdb: ($sc_abuse | num_or_null),
                proxycheck: ($sc_pcheck | num_or_null),
                ipapi_is: {
                    percent: ($sc_ipapi_pct | num_or_null),
                    level: (if ($sc_ipapi_pct | num_or_null) == null then null else ($sc_ipapi_lvl | str_or_null) end)
                },
                ipregistry: ($sc_ipreg | num_or_null),
                ipdata: ($sc_ipdata | num_or_null),
                dbip: ($sc_dbip | num_or_null)
            },
            risk_factors: $risk_factors,
            streaming_ai: $streaming_ai,
            cdn_edge: $cdn_edge,
            mail_mx: $mail,
            dnsbl: {
                total: $rbl_total,
                checked: ($rbl_total - ($rbl_skipped | length)),
                listed_count: ($rbl_listed | length),
                listed: $rbl_listed,
                skipped: $rbl_skipped
            }
        }' > "$out_file"
}

# ==============================================================================
# ORCHESTRATOR FOR A SINGLE STACK (-4 or -6)
# ==============================================================================
run_check_for_stack() {
    local ipv_mode="$1"
    local ipv_label="$2"
    local target_ip="$3"
    local is_local="$4"

    local tmp_dir="$BASE_TMP/${ipv_label}"
    mkdir -p "$tmp_dir"

    fetch_ip_databases "$ipv_mode" "$target_ip" "$is_local" "$tmp_dir"
    if ((is_local == 1)); then
        [[ "$SKIP_STREAM" == false ]] && {
            fetch_streaming_and_ai "$ipv_mode" "$tmp_dir"
            fetch_cdn_and_web "$ipv_mode" "$tmp_dir"
        }
        [[ "$SKIP_MAIL" == false ]] && fetch_mail_checks "$ipv_mode" "$tmp_dir"
    fi
    fetch_dnsbl_checks "$target_ip" "$tmp_dir"

    local disp_ip="$target_ip"
    [[ "$MASK_IP" == true ]] && disp_ip=$(mask_ip_addr "$target_ip")

    wait_with_spinner "Checking ${ipv_label} quality (${disp_ip})"

    local -A R=()
    parse_stack_data "$target_ip" "$ipv_label" "$is_local" "$tmp_dir"

    if [[ "$JSON_MODE" == true ]]; then
        render_json_report "$ipv_label" "$disp_ip" "$target_ip" "$is_local" "$tmp_dir" "$BASE_TMP/result_${ipv_label}.json"
    else
        render_text_report "$ipv_label" "$disp_ip" "$target_ip" "$is_local" "$tmp_dir"
    fi
}

# ==============================================================================
# ENTRY POINT
# ==============================================================================
main() {
    check_deps

    if [[ -n "$CUSTOM_IP" ]]; then
        if ! is_valid_ipv4 "$CUSTOM_IP" && ! is_valid_ipv6 "$CUSTOM_IP"; then
            printf '%s[✗]%s Invalid IP address: %s\n' "$C_RED" "$C_RESET" "$CUSTOM_IP" >&2
            exit 1
        fi
    fi

    fetch_maxmind_token &
    if [[ -z "$CUSTOM_IP" ]]; then
        if [[ "$STACK_MODE" == "dual" || "$STACK_MODE" == "4" ]]; then
            (detect_public_ip "-4" > "$BASE_TMP/my_ipv4" || true) &
        fi
        if [[ "$STACK_MODE" == "dual" || "$STACK_MODE" == "6" ]]; then
            (detect_public_ip "-6" > "$BASE_TMP/my_ipv6" || true) &
        fi
    fi
    wait_with_spinner "Initializing session"

    if [[ -n "$CUSTOM_IP" ]]; then
        if [[ "$CUSTOM_IP" == *":"* ]]; then
            run_check_for_stack "-6" "IPv6" "$CUSTOM_IP" 0
        else
            run_check_for_stack "-4" "IPv4" "$CUSTOM_IP" 0
        fi
    else
        local ipv4_addr="" ipv6_addr=""
        [[ -s "$BASE_TMP/my_ipv4" ]] && ipv4_addr=$(<"$BASE_TMP/my_ipv4")
        [[ -s "$BASE_TMP/my_ipv6" ]] && ipv6_addr=$(<"$BASE_TMP/my_ipv6")

        if [[ -z "$ipv4_addr" && -z "$ipv6_addr" ]]; then
            printf '%s[✗]%s Could not detect public IPv4 or IPv6 address.\n' "$C_RED" "$C_RESET" >&2
            exit 1
        fi

        [[ -n "$ipv4_addr" ]] && run_check_for_stack "-4" "IPv4" "$ipv4_addr" 1
        [[ -n "$ipv6_addr" ]] && run_check_for_stack "-6" "IPv6" "$ipv6_addr" 1
    fi

    if [[ "$JSON_MODE" == true ]]; then
        jq -s --arg report_time "$REPORT_TIME" '{report_time: $report_time, results: .}' "$BASE_TMP"/result_*.json
    else
        printf '\n'
    fi
}

main
