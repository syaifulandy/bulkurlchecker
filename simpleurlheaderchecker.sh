#!/bin/bash

############################################
# CONFIG
############################################

INPUT="target.txt"
OUTPUT="php_version.csv"
PARALLEL=30
RETRY=1

############################################
# HELP
############################################

show_help() {
cat << EOF

Usage:
  $0 [options]

Options:
  -i FILE   Input file (default: target.txt)
  -o FILE   Output file (default: php_version.csv)
  -p NUM    Parallel workers (default: 30)
  -r NUM    Retry count (default: 1)
  -h        Show help

Examples:
  $0
  $0 -i domains.txt
  $0 -o result.csv
  $0 -p 50 -r 2
  $0 -i domains.txt -o result.csv -p 100 -r 3

EOF
exit 0
}

while getopts "i:o:p:r:h" opt; do
    case $opt in
        i) INPUT="$OPTARG" ;;
        o) OUTPUT="$OPTARG" ;;
        p) PARALLEL="$OPTARG" ;;
        r) RETRY="$OPTARG" ;;
        h) show_help ;;
    esac
done

############################################
# CHECK INPUT
############################################

if [[ ! -f "$INPUT" ]]; then
    echo "[ERROR] Input file not found: $INPUT"
    exit 1
fi

############################################
# TMP
############################################

WORKDIR=$(mktemp -d)

CSV_DIR="$WORKDIR/csv"
FAILED_DIR="$WORKDIR/failed"
HDR_DIR="$WORKDIR/hdr"

mkdir -p "$CSV_DIR"
mkdir -p "$FAILED_DIR"
mkdir -p "$HDR_DIR"

export WORKDIR
export CSV_DIR
export FAILED_DIR
export HDR_DIR

############################################
# DNS RESOLVE
############################################

resolve_ip() {

    local host="$1"
    local ip=""

    ip=$(curl -s \
        --connect-timeout 3 \
        --max-time 5 \
        "https://cloudflare-dns.com/dns-query?name=${host}&type=A" \
        -H "accept: application/dns-json" \
        2>/dev/null \
        | jq -r '.Answer[]?.data' 2>/dev/null \
        | grep -Eo '^([0-9]{1,3}\.){3}[0-9]{1,3}$' \
        | head -n1)

    if [[ -z "$ip" ]]; then
        ip=$(dig +short "$host" A 2>/dev/null \
            | grep -Eo '^([0-9]{1,3}\.){3}[0-9]{1,3}$' \
            | head -n1)
    fi

    echo "$ip"
}

############################################
# CLEAN CSV FIELD
############################################

clean_field() {

    echo "$1" \
        | tr '\r\n' ' ' \
        | sed 's/[[:space:]]\+/ /g' \
        | sed 's/^ *//;s/ *$//'
}

############################################
# EXTRACT EXTRA HEADERS (ALL HOPS)
############################################

extract_extra_headers() {

    local headers="$1"

    echo "$headers" \
        | tr -d '\r' \
        | awk '
            BEGIN { IGNORECASE = 1 }
            /^[a-z0-9-]+:[[:space:]]*/ {
                split($0, parts, ":")
                name = parts[1]
                sub(/^[^:]+:[[:space:]]*/, "", $0)
                val = $0
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)

                lname = tolower(name)
                if (lname == "content-length" || lname == "date" || lname == "content-type" || lname == "set-cookie" || lname == "etag" || lname == "cache-control" || lname == "pragma" || lname == "expires" || lname == "strict-transport-security" || lname == "content-security-policy" || lname == "x-content-type-options" || lname == "referrer-policy" || lname == "permissions-policy" || lname == "alt-svc" || lname == "nel" || lname == "report-to" || lname == "cf-ray") {
                    next
                }

                if (lname ~ /(version|owa|exchange|feserver|beserver|aspnet|powered|generator|backend|upstream|proxy|via|served-by|runtime|framework|engine|drupal|wp-|joomla|laravel|symfony|node|gunicorn|uvicorn|werkzeug|passenger|phusion|tomcat|jetty|jboss|weblogic|iis|apache|nginx|envoy|traefik|haproxy|cdn|cache|frame-options)/) {
                    key = tolower(name) "=" tolower(val)
                    entry = name ": " val
                    if (!(key in seen)) {
                        seen[key] = 1
                        out[++n] = entry
                    }
                }
            }
            END {
                for (i = 1; i <= n; i++) {
                    printf "%s%s", out[i], (i < n ? " | " : "")
                }
            }
        '
}

############################################
# IP TYPE
############################################

split_ip() {

    local ip="$1"

    if [[ -z "$ip" || "$ip" == "N/A" ]]; then
        echo "-|-"
        return
    fi

    # RFC1918 + CGNAT
    if [[ "$ip" =~ ^10\. ]] || \
       [[ "$ip" =~ ^192\.168\. ]] || \
       [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] || \
       [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then

        echo "-|$ip"
    else
        echo "$ip|-"
    fi
}

check_ssl() {

    local host="$1"

    timeout 10 openssl s_client \
        -servername "$host" \
        -connect "${host}:443" \
        </dev/null 2>/dev/null \
        | openssl x509 -noout -enddate 2>/dev/null \
        | cut -d= -f2
}

to_epoch() {

    local d="$1"

    # GNU date (Linux)
    date -d "$d" +%s 2>/dev/null && return

    # BSD date (macOS)
    date -j -f "%b %d %T %Y %Z" "$d" "+%s" 2>/dev/null && return
}

############################################
# URL NORMALIZATION
############################################

normalize_url() {

    local target="$1"

    if [[ "$target" =~ ^https?:// ]]; then
        echo "$target"
        return
    fi

    if curl -ksI \
        --connect-timeout 3 \
        --max-time 5 \
        "https://$target" >/dev/null 2>&1; then

        echo "https://$target"
        return
    fi

    if curl -sI \
        --connect-timeout 3 \
        --max-time 5 \
        "http://$target" >/dev/null 2>&1; then

        echo "http://$target"
        return
    fi

    echo "https://$target"
}

############################################
# PROCESS URL
############################################

process_url() {

    local raw_url="$1"

    [[ -z "$raw_url" ]] && return

    raw_url=$(echo "$raw_url" | xargs)

    [[ -z "$raw_url" ]] && return
    [[ "$raw_url" =~ ^# ]] && return

    url=$(normalize_url "$raw_url")

    host=$(echo "$url" \
        | sed -E 's#https?://##' \
        | cut -d/ -f1 \
        | cut -d: -f1)

    hash=$(echo -n "$url" | shasum | awk '{print $1}')

    ip=$(resolve_ip "$host")

    hdr_file="$HDR_DIR/${hash}_$$.txt"
    rm -f "$hdr_file"

    set +e
    page_info=$(curl -ksLD "$hdr_file" \
        --connect-timeout 5 \
        --max-time 20 \
        --max-redirs 5 \
        -w "\nFINALURL:%{url_effective}\nREDIRECTS:%{num_redirects}\nHTTPSTATUS:%{http_code}" \
        "$url" 2>/dev/null)
    curl_rc=$?
    set -e

    status_code=$(echo "$page_info" \
        | sed -n 's/^HTTPSTATUS://p' \
        | tail -n1)

    final_url=$(echo "$page_info" \
        | sed -n 's/^FINALURL://p' \
        | tail -n1)

    redirect_count=$(echo "$page_info" \
        | sed -n 's/^REDIRECTS://p' \
        | tail -n1)

    title=$(echo "$page_info" \
        | head -c 16384 \
        | grep -oim1 '<title[^>]*>.*</title>' \
        | sed -E 's#<title[^>]*>(.*)</title>#\1#I')

    headers=$(cat "$hdr_file" 2>/dev/null)
    rm -f "$hdr_file"

    redirect_status="OK"
    if [[ "$curl_rc" -eq 47 ]]; then
        redirect_status="MAX_5_EXCEEDED"
        [[ -z "$status_code" || "$status_code" == "000" ]] && status_code="302"
    fi

    ssl_status="HTTP_ONLY"
    ssl_days="N/A"

    final_host=$(echo "$final_url" \
        | sed -E 's#https?://##' \
        | cut -d/ -f1 \
        | cut -d: -f1)

    [[ -z "$final_host" ]] && final_host="$host"

    if [[ "$final_url" =~ ^https:// ]]; then

        expiry=$(check_ssl "$final_host")

        if [[ -n "$expiry" ]]; then

            expiry_epoch=$(to_epoch "$expiry")

            if [[ -n "$expiry_epoch" ]]; then

                now_epoch=$(date +%s)

                diff_days=$(( (expiry_epoch - now_epoch) / 86400 ))

                if (( diff_days < 0 )); then
                    ssl_status="EXPIRED"
                else
                    ssl_status="OK"
                fi

                ssl_days="$diff_days"

            else
                ssl_status="SSL_ERROR"
                ssl_days="N/A"
            fi

        else
            ssl_status="SSL_ERROR"
        fi
    fi

    server=$(echo "$headers" \
        | tr -d '\r' \
        | grep -im1 '^server:' \
        | sed 's/^[Ss]erver:[[:space:]]*//')

    x_powered_by=$(echo "$headers" \
        | tr -d '\r' \
        | grep -im1 '^x-powered-by:' \
        | sed 's/^[Xx]-[Pp]owered-[Bb]y:[[:space:]]*//')

    content_length=$(echo "$headers" \
        | tr -d '\r' \
        | grep -i '^content-length:' \
        | tail -n1 \
        | awk '{print $2}')

    php_version=$(echo "$headers" \
        | tr -d '\r' \
        | grep -i '^x-powered-by:' \
        | grep -oE 'PHP/[0-9.]+' \
        | head -n1 \
        | cut -d/ -f2)

    extra_headers=$(extract_extra_headers "$headers")

    server=$(clean_field "$server")
    x_powered_by=$(clean_field "$x_powered_by")
    php_version=$(clean_field "$php_version")
    title=$(clean_field "$title")
    final_url=$(clean_field "$final_url")
    content_length=$(clean_field "$content_length")
    extra_headers=$(clean_field "$extra_headers")

    server=${server//\"/\"\"}
    x_powered_by=${x_powered_by//\"/\"\"}
    php_version=${php_version//\"/\"\"}
    title=${title//\"/\"\"}
    final_url=${final_url//\"/\"\"}
    content_length=${content_length//\"/\"\"}
    ssl_status=${ssl_status//\"/\"\"}
    ssl_days=${ssl_days//\"/\"\"}
    redirect_status=${redirect_status//\"/\"\"}
    extra_headers=${extra_headers//\"/\"\"}

    [[ -z "$status_code" ]] && status_code="000"
    [[ -z "$ip" ]] && ip="N/A"
    IFS='|' read -r ip_internet ip_intranet <<< "$(split_ip "$ip")"

    [[ -z "$server" ]] && server="N/A"
    [[ -z "$x_powered_by" ]] && x_powered_by="N/A"
    [[ -z "$php_version" ]] && php_version="N/A"
    [[ -z "$title" ]] && title="N/A"
    [[ -z "$final_url" ]] && final_url="$url"
    [[ -z "$redirect_count" ]] && redirect_count="0"
    [[ -z "$content_length" ]] && content_length="N/A"
    [[ -z "$extra_headers" ]] && extra_headers="N/A"

    echo "\"$url\",\"$final_url\",\"$redirect_count\",\"$redirect_status\",\"$title\",\"$ip_internet\",\"$ip_intranet\",\"$status_code\",\"$content_length\",\"$server\",\"$x_powered_by\",\"$php_version\",\"$ssl_status\",\"$ssl_days\",\"$extra_headers\"" \
        > "$CSV_DIR/${hash}.csv"

    if [[ "$status_code" == "000" && "$redirect_status" != "MAX_5_EXCEEDED" ]]; then
        echo "$raw_url" > "$FAILED_DIR/${hash}.txt"
    fi

    printf "[%s] %s | %s | %s | %s\n" \
        "$status_code" \
        "$host" \
        "$php_version" \
        "$redirect_status" \
        "$extra_headers"
}

export -f resolve_ip
export -f clean_field
export -f extract_extra_headers
export -f split_ip
export -f check_ssl
export -f to_epoch
export -f normalize_url
export -f process_url

############################################
# PASS 1
############################################

echo "[*] Input    : $INPUT"
echo "[*] Output   : $OUTPUT"
echo "[*] Parallel : $PARALLEL"
echo "[*] Retry    : $RETRY"
echo

grep -v '^[[:space:]]*$' "$INPUT" \
| xargs -P "$PARALLEL" -I{} bash -c 'process_url "$1"' _ "{}"

############################################
# RETRY
############################################

for ((i=1;i<=RETRY;i++)); do

    FAILED_COUNT=$(find "$FAILED_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')

    [[ "$FAILED_COUNT" == "0" ]] && break

    echo
    echo "[*] Retry Pass $i ($FAILED_COUNT targets)"

    RETRY_FILE=$(mktemp)

    find "$FAILED_DIR" -type f -exec cat {} \; \
        | sort -u > "$RETRY_FILE"

    rm -f "$FAILED_DIR"/*.txt 2>/dev/null

    cat "$RETRY_FILE" \
    | xargs -P "$PARALLEL" -I{} bash -c 'process_url "$1"' _ "{}"

    rm -f "$RETRY_FILE"

done

############################################
# BUILD OUTPUT
############################################
echo "url,final_url,redirect_count,redirect_status,title,ip_internet,ip_intranet,status_code,content_length,server,x_powered_by,php_version,ssl_status,ssl_days_remaining,extra_headers" > "$OUTPUT"

find "$CSV_DIR" -name "*.csv" -type f \
| sort \
| while read f; do
    cat "$f"
done >> "$OUTPUT"

FINAL_FAILED=$(find "$FAILED_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')

echo
echo "========================================"
echo "Done"
echo "Output File : $OUTPUT"
echo "Failed      : $FINAL_FAILED"
echo "========================================"

rm -rf "$WORKDIR"
