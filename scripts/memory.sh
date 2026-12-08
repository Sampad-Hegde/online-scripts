#!/bin/sh
# shellcheck shell=sh disable=SC2086,SC2012,SC3043
#@name        memory
#@title       Deep RAM inspection, pattern test & full load test
#@description Full RAM inventory (brand, DRAM die, rank, serial, base & XMP/EXPO freq, CL timings via DMI+SPD), 12-pass cold & hot pattern test, bandwidth/latency benchmark, and sustained full memory load soak
#@root        recommended
#@params      duration,threads,interval,baseline,mem_pct,passes,fade,mem_load
#@include _lib.sh

os_init "memory"

# ======================================================================
#  settings
# ======================================================================
DURATION=${DURATION:-60}         # full load soak length in seconds
THREADS=${THREADS:-0}            # worker threads (0 = all logical CPUs)
INTERVAL=${INTERVAL:-1}          # telemetry sample interval (seconds)
BASELINE=${BASELINE:-8}          # idle baseline before load soak (seconds)
MEM_PCT=${MEM_PCT:-75}           # share of *available* RAM to pattern-test / load
PASSES=${PASSES:-1}              # cold 12-pass test cycles
FADE=${FADE:-5}                  # bit-fade / retention dwell seconds
MEM_LOAD=${MEM_LOAD:-1}          # 1 = run sustained full load soak + hot re-verify
ENGINE=${ENGINE:-auto}           # auto | c | memtester | python | stress-ng

while [ $# -gt 0 ]; do
    case "$1" in
        --duration|-d)  DURATION="$2"; shift 2 ;;
        --threads|-t)   THREADS="$2"; shift 2 ;;
        --interval|-i)  INTERVAL="$2"; shift 2 ;;
        --baseline|-b)  BASELINE="$2"; shift 2 ;;
        --mem-pct|-m)   MEM_PCT="$2"; shift 2 ;;
        --passes|-p)    PASSES="$2"; shift 2 ;;
        --fade|-f)      FADE="$2"; shift 2 ;;
        --engine|-e)    ENGINE="$2"; shift 2 ;;
        --no-load)      MEM_LOAD=0; shift ;;
        *) shift ;;
    esac
done

NPROC=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
case "$NPROC" in ''|*[!0-9]*|0) NPROC=1 ;; esac
[ "$THREADS" = "0" ] && THREADS="$NPROC"

case "$DURATION" in ''|*[!0-9]*) DURATION=60 ;; esac
case "$THREADS"  in ''|*[!0-9]*|0) THREADS="$NPROC" ;; esac
case "$INTERVAL" in ''|*[!0-9]*|0) INTERVAL=1 ;; esac
case "$BASELINE" in ''|*[!0-9]*) BASELINE=8 ;; esac
case "$MEM_PCT"  in ''|*[!0-9]*) MEM_PCT=75 ;; esac
case "$PASSES"   in ''|*[!0-9]*|0) PASSES=1 ;; esac
case "$FADE"     in ''|*[!0-9]*) FADE=5 ;; esac
[ "$DURATION" -gt 3600 ] && DURATION=3600
[ "$DURATION" -lt 5 ]    && DURATION=5
[ "$MEM_PCT" -gt 90 ]    && MEM_PCT=90
[ "$MEM_PCT" -lt 10 ]    && MEM_PCT=10
[ "$PASSES" -gt 20 ]     && PASSES=20
[ "$FADE" -gt 300 ]      && FADE=300
[ "$THREADS" -gt 256 ]   && THREADS=256

# allow tests to override /proc/meminfo or SPD EEPROM locations
OS_PROC=${OS_PROC:-/proc}
OS_SPD_DIR=${OS_SPD_DIR:-}

# ======================================================================
#  cleanup & signal handling
# ======================================================================
LOAD_PIDS=''
stop_load() {
    touch "$OS_TMP/stop" 2>/dev/null
    [ -n "$LOAD_PIDS" ] && kill $LOAD_PIDS 2>/dev/null
    have pkill && pkill -P $$ 2>/dev/null
    LOAD_PIDS=''
}
trap 'stop_load; os_cleanup; exit 130' INT
trap 'stop_load; os_cleanup; exit 143' TERM
trap 'stop_load; os_cleanup' EXIT

# ======================================================================
#  helpers: DMI, JEDEC manufacturer lookup, EDAC, DIMM temp sensors
# ======================================================================
HAS_DMIDECODE=0
if [ "$OS_ROOT" = "1" ] && ensure_cmd dmidecode; then
    HAS_DMIDECODE=1
elif have dmidecode && dmidecode -t 17 >/dev/null 2>&1; then
    # also works when a test harness provides a fake dmidecode in PATH
    HAS_DMIDECODE=1
fi

dmi_fields() {
    [ "$HAS_DMIDECODE" = "1" ] || return 1
    $SUDO dmidecode -t "$1" 2>/dev/null | awk -v keys="$2" '
    function flush() {
        if (inr && got) {
            out = ""
            for (i=1; i<=nk; i++) {
                v = V[K[i]]
                gsub(/\|/, "/", v)
                out = out (i>1 ? "|" : "") v
            }
            print out
        }
        inr = 0; got = 0; delete V
    }
    BEGIN { nk = split(keys, K, "|") }
    /^Handle / { flush(); inr = 1; next }
    inr && /^[ \t]/ {
        line = $0
        sub(/^[ \t]+/, "", line)
        p = index(line, ": ")
        if (p > 0) { V[substr(line, 1, p-1)] = substr(line, p+2); got = 1 }
    }
    END { flush() }'
}

# Resolve common JEDEC 2-byte hex manufacturer codes sometimes emitted raw by
# SMBIOS (e.g. "04CD", "029E", "80AD", "80CE", "802C", "0198", "059B").
jedec_brand() {
    _raw=$(trim "$1")
    _u=$(printf '%s' "$_raw" | tr '[:lower:]' '[:upper:]' | sed 's/^0X//')
    case "$_u" in
        802C|002C|2C00|022C) echo "Micron" ;;
        80AD|00AD|AD00|80AD000080AD) echo "SK Hynix" ;;
        80CE|00CE|CE00|80CE000080CE) echo "Samsung" ;;
        0198|8198|9801) echo "Kingston" ;;
        029E|829E|9E02) echo "Corsair" ;;
        04CD|84CD|CD04) echo "G.Skill" ;;
        059B|859B|9B05|0B9B) echo "Crucial" ;;
        04CB|84CB|CB04) echo "ADATA" ;;
        04EF|84EF|EF04) echo "Team Group" ;;
        02FE|82FE|FE02) echo "Elpida" ;;
        030B|830B|0B03) echo "Nanya" ;;
        014F|814F|4F01) echo "Transcend" ;;
        03DA|83DA|DA03|017A|817A) echo "Apacer" ;;
        0502|8502|0702|8702) echo "Patriot" ;;
        0194|8194) echo "Smart Modular" ;;
        06F1|86F1) echo "Netac" ;;
        0634|8634) echo "Super Talent" ;;
        0325|8325) echo "Kingmax" ;;
        04B3|84B3) echo "Innodisk" ;;
        01BA|81BA) echo "PNY" ;;
        0313|8313) echo "GeIL" ;;
        0383|8383) echo "Mushkin" ;;
        069D|869D) echo "Klevv (Essencore)" ;;
        099E|899E) echo "Lexar" ;;
        0443|8443) echo "RAMAXEL" ;;
        0420|8420) echo "Kioxia" ;;
        0000|FFFF|'') printf '%s' "$_raw" ;;
        *) printf '%s' "$_raw" ;;
    esac
}

rank_label() {
    case "$1" in
        1) echo "1R (Single Rank)" ;;
        2) echo "2R (Dual Rank)" ;;
        3) echo "3R (Triple Rank)" ;;
        4) echo "4R (Quad Rank)" ;;
        *) dv "$1" ;;
    esac
}

num_mts() {
    # extract numeric MT/s from "3200 MT/s" or "6000 MHz"
    printf '%s' "$1" | awk '{ for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+$/) { print $i; exit } }'
}

# Probe EDAC memory controllers for CE/UE counts -> "mc_count ce_total ue_total"
edac_totals() {
    _mc=0; _ce=0; _ue=0
    for _d in "$OS_SYSFS"/devices/system/edac/mc/mc*; do
        [ -d "$_d" ] || continue
        _mc=$((_mc + 1))
        _c=$(rd "$_d/ce_count")
        _u=$(rd "$_d/ue_count")
        case "$_c" in ''|*[!0-9]*) _c=0 ;; esac
        case "$_u" in ''|*[!0-9]*) _u=0 ;; esac
        _ce=$((_ce + _c))
        _ue=$((_ue + _u))
    done
    printf '%d %d %d\n' "$_mc" "$_ce" "$_ue"
}

# Scan kernel logs for MCE / EDAC / hardware memory / OOM errors
klog_mem_errors() {
    _out="$1"
    : > "$_out"
    _pat='(Machine check|MCE|Hardware Error|EDAC .*error|EDAC MC[0-9]|memory error|Uncorrected.*error|Corrected.*error|bad_page|Memory failure|Out of memory|Killed process)'
    if have dmesg; then
        $SUDO dmesg 2>/dev/null | grep -iE "$_pat" > "$_out" || true
    elif have journalctl; then
        $SUDO journalctl -k --no-pager 2>/dev/null | grep -iE "$_pat" > "$_out" || true
    fi
}

# Discover DIMM thermal sensors (jc42 / spd5118 / hwmon labels mentioning DIMM/DRAM/DDR)
DIMM_TEMPS="$OS_TMP/dimm_sensors"
: > "$DIMM_TEMPS"
os_find_dimm_temps() {
    : > "$DIMM_TEMPS"
    for _h in "$OS_SYSFS"/class/hwmon/hwmon*; do
        [ -d "$_h" ] || continue
        _nm=$(rd "$_h/name")
        for _ti in "$_h"/temp*_input; do
            [ -r "$_ti" ] || continue
            _lb=$(rd "${_ti%_input}_label")
            _match=0
            case "$_nm" in
                jc42|spd5118|dimm*|dram*) _match=1 ;;
            esac
            case "$_lb" in
                *DIMM*|*dimm*|*DRAM*|*dram*|*DDR*|*ddr*|*MEM*|*Memory*) _match=1 ;;
            esac
            if [ "$_match" = "1" ]; then
                _tag="$_nm"
                [ -n "$_lb" ] && _tag="$_nm/$_lb" || _tag="$_nm/$(basename "${_ti%_input}")"
                printf '%s\t%s\n' "$_ti" "$_tag" >> "$DIMM_TEMPS"
            fi
        done
    done
}

# Return max DIMM temperature in millidegrees C across all DIMM sensors
dimm_max_temp_mc() {
    _mx=''
    while IFS="$TAB" read -r _p _l; do
        [ -r "$_p" ] || continue
        _v=$(rd "$_p")
        case "$_v" in ''|*[!0-9-]*) continue ;; esac
        if [ -z "$_mx" ] || [ "$_v" -gt "$_mx" ]; then _mx="$_v"; fi
    done < "$DIMM_TEMPS"
    printf '%s' "$_mx"
}

mem_used_pct() {
    awk '
        /^MemTotal:/     { t = $2 }
        /^MemAvailable:/ { a = $2 }
        /^MemFree:/      { f = $2 }
        END {
            if (t <= 0) exit
            av = (a > 0) ? a : f
            printf "%d\n", int(((t - av) * 100 / t) + 0.5)
        }' "$OS_PROC/meminfo" 2>/dev/null
}

# ======================================================================
#  1. COMPLETE RAM HARDWARE INVENTORY (DMI + SPD EEPROM + EDAC)
# ======================================================================
hdr "1. RAM HARDWARE INVENTORY"

# Load sensor & I2C/SPD drivers gently when root so SPD EEPROMs & DIMM
# thermal sensors appear even on a fresh live USB boot.
os_try_sensor_modules >/dev/null 2>&1 || true
if [ "$OS_ROOT" = "1" ] && have modprobe; then
    for _m in i2c-dev i2c-i801 i2c-piix4 i2c-smbus spd5118 ee1004 eeprom at24 jc42; do
        $SUDO modprobe "$_m" 2>/dev/null || true
    done
fi

os_find_cpu_temp >/dev/null 2>&1 || true
os_find_rapl >/dev/null 2>&1 || true
os_find_dimm_temps

memtotal_kb=$(awk '/^MemTotal:/{print $2; exit}' "$OS_PROC/meminfo" 2>/dev/null)
memavail_kb=$(awk '/^MemAvailable:/{print $2; exit}' "$OS_PROC/meminfo" 2>/dev/null)
memfree_kb=$(awk '/^MemFree:/{print $2; exit}' "$OS_PROC/meminfo" 2>/dev/null)
cached_kb=$(awk '/^Cached:/{print $2; exit}' "$OS_PROC/meminfo" 2>/dev/null)
swaptotal_kb=$(awk '/^SwapTotal:/{print $2; exit}' "$OS_PROC/meminfo" 2>/dev/null)
swapfree_kb=$(awk '/^SwapFree:/{print $2; exit}' "$OS_PROC/meminfo" 2>/dev/null)
[ -z "$memavail_kb" ] && memavail_kb="$memfree_kb"
case "$memtotal_kb" in ''|*[!0-9]*) memtotal_kb=0 ;; esac
case "$memavail_kb" in ''|*[!0-9]*) memavail_kb=0 ;; esac
case "$cached_kb"   in ''|*[!0-9]*) cached_kb=0 ;; esac
case "$swaptotal_kb" in ''|*[!0-9]*) swaptotal_kb=0 ;; esac
case "$swapfree_kb"  in ''|*[!0-9]*) swapfree_kb=0 ;; esac

# DMI Type 16 (Physical Memory Array)
maxcap='-'; ndev='-'; ecc='-'
if [ "$HAS_DMIDECODE" = "1" ]; then
    _arr=$(dmi_fields 16 'Maximum Capacity|Number Of Devices|Error Correction Type' | head -1)
    maxcap=$(printf '%s' "$_arr" | awk -F'|' '{print $1}')
    ndev=$(printf '%s' "$_arr" | awk -F'|' '{print $2}')
    ecc=$(printf '%s' "$_arr" | awk -F'|' '{print $3}')
    [ -z "$ndev" ] && ndev='-'
fi

# DMI Type 17 (Memory Device - all fields)
: > "$OS_TMP/dimms"
DIMM_USED=0
DMI_CFG_MTS=0
DMI_RATED_MTS=0
DMI_TYPE=''
DMI_ECC_WIDTH=0
if [ "$HAS_DMIDECODE" = "1" ]; then
    dmi_fields 17 'Locator|Bank Locator|Size|Type|Type Detail|Form Factor|Rank|Speed|Configured Memory Speed|Configured Clock Speed|Manufacturer|Part Number|Serial Number|Asset Tag|Data Width|Total Width|Configured Voltage|Minimum Voltage|Maximum Voltage|Module Manufacturer ID' \
        > "$OS_TMP/dimms"
    DIMM_USED=$(awk -F'|' '$3 != "" && $3 !~ /No Module/ { n++ } END { print n+0 }' "$OS_TMP/dimms")
fi

# NUMA nodes
NUMA_NODES=0
for _nd in "$OS_SYSFS"/devices/system/node/node[0-9]*; do
    [ -d "$_nd" ] && NUMA_NODES=$((NUMA_NODES + 1))
done
[ "$NUMA_NODES" = "0" ] && NUMA_NODES=1

# EDAC pre-test snapshot
# shellcheck disable=SC2046
set -- $(edac_totals)
EDAC_MC="$1"; EDAC_CE_BEFORE="$2"; EDAC_UE_BEFORE="$3"

DIMM_SENSOR_CNT=$(wc -l < "$DIMM_TEMPS" | tr -d ' ')

t_open "MEMORY OVERVIEW"
t_row "Total installed"  "$(size_h $((memtotal_kb * 1024)))"
t_row "Available now"    "$(size_s $((memavail_kb * 1024)))  $CD(cached: $(size_s $((cached_kb * 1024))))$CR"
t_row "Swap"             "$(size_s $((swaptotal_kb * 1024)))  $CD(used: $(size_s $(((swaptotal_kb - swapfree_kb) * 1024))))$CR"
if [ "$ndev" = "-" ]; then
    t_row "Slots populated" "$DIMM_USED $CD(total slot count not reported by firmware)$CR"
else
    t_row "Slots populated" "$DIMM_USED of $ndev"
fi
t_row "Max array capacity" "$(dv "$maxcap")"
if [ "$ecc" = "None" ]; then
    t_row "Error correction" "None (non-ECC)"
else
    t_row "Error correction" "$(dv "$ecc")"
fi
if [ "$EDAC_MC" -gt 0 ]; then
    t_row "EDAC / ECC driver" "$EDAC_MC memory controller(s) active  (CE: $EDAC_CE_BEFORE, UE: $EDAC_UE_BEFORE)"
else
    t_row "EDAC / ECC driver" "none active $CD(non-ECC hardware or no EDAC kernel driver)$CR"
fi
t_row "NUMA nodes"         "$NUMA_NODES"
if [ "$DIMM_SENSOR_CNT" -gt 0 ]; then
    _dtnow=$(dimm_max_temp_mc)
    _dtstr='-'
    [ -n "$_dtnow" ] && _dtstr=$(awk -v t="$_dtnow" 'BEGIN{ printf "%.1f C", t/1000 }')
    t_row "DIMM temp sensors" "$DIMM_SENSOR_CNT sensor(s) detected  (max now: $_dtstr)"
else
    t_row "DIMM temp sensors" "none exposed $CD(board/DIMM has no TSOD or jc42/spd5118 sensor)$CR"
fi
t_end

# ---- Per-DIMM DMI Table ----
MIXED_BRAND=0; MIXED_SIZE=0; MIXED_SPEED=0; MIXED_RANK=0
FIRST_BRAND=''; FIRST_SIZE=''; FIRST_SPEED=''; FIRST_RANK=''

if [ -s "$OS_TMP/dimms" ]; then
    t_head "MEMORY MODULES (DMI / SMBIOS)" \
        "SLOT" "SIZE" "TYPE" "RANK" "BRAND" "PART NUMBER" "SERIAL" "BASE/RATED" "CONFIGURED" "VOLTAGE" "WIDTH"
    while IFS='|' read -r loc bank sz typ tdet ff rank spd cspd cclk man pn ser atag dw tw cv minv maxv mid; do
        [ -z "$sz" ] && continue
        _slot=$(dv "$loc")
        [ -n "$bank" ] && [ "$bank" != "Not Specified" ] && [ "$bank" != "Unknown" ] && \
            [ "$bank" != "None" ] && [ "$bank" != "$loc" ] && _slot="$_slot ($bank)"
        case "$sz" in
            *'No Module'*)
                t_row "$_slot" "empty" "-" "-" "-" "-" "-" "-" "-" "-" "-"
                continue
                ;;
        esac
        _cfg="$cspd"; [ -z "$_cfg" ] && _cfg="$cclk"
        _brand=$(jedec_brand "$(dv "$man" '')")
        [ -z "$_brand" ] && _brand=$(jedec_brand "$(dv "$mid" '')")
        _brand=$(dv "$_brand")
        _rk=$(rank_label "$rank")
        _volt=$(dv "$cv")
        if [ "$_volt" = "-" ] && [ -n "$minv" ] && [ "$minv" != "Unknown" ]; then
            _volt="$minv"
            [ -n "$maxv" ] && [ "$maxv" != "Unknown" ] && [ "$maxv" != "$minv" ] && _volt="$minv-$maxv"
        fi
        _w="-"
        _dwn=$(num_mts "$dw"); _twn=$(num_mts "$tw")
        if [ -n "$_dwn" ] && [ -n "$_twn" ]; then
            if [ "$_twn" -gt "$_dwn" ] 2>/dev/null; then
                _w="${_dwn}/${_twn}b (ECC)"
                DMI_ECC_WIDTH=1
            else
                _w="${_dwn}b"
            fi
        fi
        _tsum=$(trim "$(dv "$typ" '') $(dv "$ff" '')")
        case "$tdet" in
            *Registered*) _tsum="$_tsum RDIMM" ;;
            *Unbuffered*) _tsum="$_tsum UDIMM" ;;
        esac

        t_row "$_slot" "$sz" "$(dv "$_tsum")" "$_rk" "$_brand" \
              "$(dv "$pn")" "$(dv "$ser")" "$(dv "$spd")" "$(dv "$_cfg")" "$_volt" "$_w"

        # track highest configured / rated speeds & consistency across sticks
        _cm=$(num_mts "$_cfg"); _rm=$(num_mts "$spd")
        [ -n "$_cm" ] && [ "$_cm" -gt "$DMI_CFG_MTS" ] 2>/dev/null && DMI_CFG_MTS="$_cm"
        [ -n "$_rm" ] && [ "$_rm" -gt "$DMI_RATED_MTS" ] 2>/dev/null && DMI_RATED_MTS="$_rm"
        [ -z "$DMI_TYPE" ] && [ -n "$typ" ] && DMI_TYPE="$typ"

        if [ -z "$FIRST_BRAND" ]; then
            FIRST_BRAND="$_brand"; FIRST_SIZE="$sz"; FIRST_SPEED="$_cm"; FIRST_RANK="$rank"
        else
            [ "$_brand" != "$FIRST_BRAND" ] && MIXED_BRAND=1
            [ "$sz"     != "$FIRST_SIZE" ]  && MIXED_SIZE=1
            [ -n "$_cm" ] && [ -n "$FIRST_SPEED" ] && [ "$_cm" != "$FIRST_SPEED" ] && MIXED_SPEED=1
            [ -n "$rank" ] && [ -n "$FIRST_RANK" ] && [ "$rank" != "$FIRST_RANK" ] && MIXED_RANK=1
        fi
    done < "$OS_TMP/dimms"
    t_note "BASE/RATED = module JEDEC/rated speed reported by SMBIOS; CONFIGURED = actual speed the RAM is running at now"
    t_note "CAS latency (CL), DRAM die brand, and XMP/EXPO profiles are stored in the SPD EEPROM (decoded below)"
    t_end
elif [ "$OS_ROOT" != "1" ]; then
    warn "per-module DMI table (brand, rank, serial, speeds) requires root (sudo)"
else
    warn "dmidecode returned no Type 17 memory module records (common in containers or minimal VMs)"
fi

# ======================================================================
#  1b. SPD EEPROM DEEP DECODE (DDR3 / DDR4 / DDR5 + XMP 2.0/3.0 + EXPO)
# ======================================================================
# Built-in raw SPD binary parser reads EEPROM sysfs nodes directly so it
# decodes DDR5, XMP 3.0, AMD EXPO, DRAM die manufacturer, serial number,
# manufacturing date, and primary timings (CL-tRCD-tRP-tRAS) even when
# decode-dimms is absent or too old for DDR5/EXPO.
SPD_FILES="$OS_TMP/spd_files"
SPD_RAW_INFO="$OS_TMP/spd_info"
SPD_PROFILES="$OS_TMP/spd_profiles"
: > "$SPD_FILES"; : > "$SPD_RAW_INFO"; : > "$SPD_PROFILES"

if [ -n "$OS_SPD_DIR" ] && [ -d "$OS_SPD_DIR" ]; then
    for _e in "$OS_SPD_DIR"/*; do
        [ -r "$_e" ] && [ -f "$_e" ] && printf '%s\n' "$_e" >> "$SPD_FILES"
    done
else
    for _drv in spd5118 ee1004 eeprom at24; do
        for _e in "$OS_SYSFS"/bus/i2c/drivers/"$_drv"/*/eeprom; do
            [ -r "$_e" ] && printf '%s\n' "$_e" >> "$SPD_FILES"
        done
    done
fi

parse_raw_spd() {
    _file="$1"
    _label=$(basename "$(dirname "$_file")")
    [ "$_label" = "$(basename "$OS_SPD_DIR")" ] && _label=$(basename "$_file")
    have od || return 1
    od -An -v -tx1 "$_file" 2>/dev/null | awk -v lbl="$_label" -v prof_out="$SPD_PROFILES" '
    function hex2dec(h,   i, c, v) {
        h = toupper(h); v = 0
        for (i=1; i<=length(h); i++) {
            c = substr(h, i, 1)
            v = v * 16 + index("0123456789ABCDEF", c) - 1
        }
        return v
    }
    function s8(x) { return (x >= 128) ? x - 256 : x }
    function u16le(o) { return b[o] + b[o+1] * 256 }
    function bcd(x) { return int(x/16)*10 + (x%16) }
    function ascii_str(s, len,   i, out, c) {
        out = ""
        for (i=s; i<s+len && i<n; i++) {
            c = b[i]
            if (c >= 32 && c <= 126) out = out sprintf("%c", c)
        }
        gsub(/^[ \t]+|[ \t]+$/, "", out)
        return (out == "" ? "-" : out)
    }
    function jedec_name(b0, b1,   bank, id, key) {
        bank = b0 % 128
        id   = b1 % 128
        key  = sprintf("%d:%02X", bank, id)
        if (key == "0:2C") return "Micron"
        if (key == "0:AD" || key == "0:2D") return "SK Hynix"
        if (key == "0:CE" || key == "0:4E") return "Samsung"
        if (key == "1:18") return "Kingston"
        if (key == "1:4F") return "Transcend"
        if (key == "1:14") return "Smart Modular"
        if (key == "1:3A") return "PNY"
        if (key == "2:1E") return "Corsair"
        if (key == "2:7E") return "Elpida"
        if (key == "3:0B") return "Nanya"
        if (key == "3:5A") return "Apacer"
        if (key == "3:13") return "GeIL"
        if (key == "3:03") return "Mushkin"
        if (key == "3:25") return "Kingmax"
        if (key == "4:4D") return "G.Skill"
        if (key == "4:4B") return "ADATA"
        if (key == "4:6F") return "Team Group"
        if (key == "4:33") return "Innodisk"
        if (key == "4:43") return "RAMAXEL"
        if (key == "5:1B") return "Crucial"
        if (key == "5:02" || key == "7:02") return "Patriot"
        if (key == "6:1D") return "Klevv (Essencore)"
        if (key == "6:71") return "Netac"
        if (key == "6:34") return "Super Talent"
        if (key == "9:1E") return "Lexar"
        if (b0 == 0 && b1 == 0) return "-"
        return sprintf("JEDEC %02X%02X", b0, b1)
    }
    function cyc(tps, tck,   v, iv) {
        if (tck <= 0 || tps <= 0) return 0
        # JEDEC standard 0.3% guardband rounding: ceil(tps * 0.997 / tck)
        v = (tps * 0.997) / tck
        iv = int(v)
        return (v > iv + 1e-9) ? iv + 1 : iv
    }
    function mts_from_tck(tck,   raw, nstd, i, std, best, d) {
        if (tck <= 0) return 0
        raw = int((2000000.0 / tck) + 0.5)
        nstd = split("800 1066 1333 1600 1866 2133 2400 2666 2933 3000 3200 3400 3466 3600 3733 3800 3866 4000 4133 4200 4266 4400 4600 4800 5000 5200 5400 5600 5800 6000 6200 6400 6600 6800 7000 7200 7400 7600 7800 8000 8200 8400 8800 9000 9200 9600", std, " ")
        best = raw
        for (i=1; i<=nstd; i++) {
            d = raw - std[i]; if (d < 0) d = -d
            if (d <= 15) { best = std[i]; break }
        }
        return best
    }
    function ddr5_volt(v,   w, f) {
        if (v == 0) return "-"
        w = int(v / 32) % 4
        f = v % 32
        if (w == 0) return "-"
        return sprintf("%.2f V", w + f * 0.05)
    }
    {
        for (i=1; i<=NF; i++) b[n++] = hex2dec($i)
    }
    END {
        if (n < 128) exit
        dt = b[2]
        if (dt != 11 && dt != 12 && dt != 18) exit   # 0x0B=DDR3, 0x0C=DDR4, 0x12=DDR5

        mtype = (dt == 11 ? "DDR3" : (dt == 12 ? "DDR4" : "DDR5"))
        mod_brand = "-"; die_brand = "-"; org = "-"; pn = "-"; ser = "-"; mdate = "-"
        base_mts = 0; base_tim = "-"; base_v = "-"

        if (dt == 12 && n >= 384) {
            # ---- DDR4 (JEDEC JESD21-C Annex L) ----
            ranks = (int(b[12] / 8) % 8) + 1
            dw    = 4 * (2 ^ (b[12] % 8))
            ecc   = int(b[13] / 8) % 4
            org   = sprintf("%dRx%d%s", ranks, dw, (ecc > 0 ? " ECC" : ""))
            tck   = b[18] * 125 + s8(b[125])
            taa   = b[24] * 125 + s8(b[123])
            trcd  = b[25] * 125 + s8(b[122])
            trp   = b[26] * 125 + s8(b[121])
            tras  = ((b[27] % 16) * 256 + b[28]) * 125
            base_mts = mts_from_tck(tck)
            base_tim = sprintf("CL%d-%d-%d-%d", cyc(taa,tck), cyc(trcd,tck), cyc(trp,tck), cyc(tras,tck))
            base_v   = "1.20 V"
            mod_brand = jedec_name(b[320], b[321])
            if (b[323] != 0 || b[324] != 0)
                mdate = sprintf("20%02d-W%02d", bcd(b[323]), bcd(b[324]))
            ser = sprintf("%02X%02X%02X%02X", b[325], b[326], b[327], b[328])
            pn  = ascii_str(329, 20)
            die_brand = jedec_name(b[350], b[351])

            # XMP 2.0 (bytes 384..486, magic 0x0C 0x4A)
            if (n >= 487 && b[384] == 12 && b[385] == 74) {
                xver = sprintf("%d.%d", int(b[387]/16), b[387]%16)
                xen  = b[386]
                for (p=1; p<=2; p++) {
                    if (int(xen / (2^(p-1))) % 2 == 0) continue
                    po = (p == 1 ? 393 : 440)
                    pv = (int(b[po]/128) % 2) + (b[po] % 128) / 100.0
                    ptck  = b[po+3]*125 + s8(b[po+38])
                    ptaa  = b[po+8]*125 + s8(b[po+37])
                    ptrcd = b[po+9]*125 + s8(b[po+36])
                    ptrp  = b[po+10]*125 + s8(b[po+35])
                    ptras = ((b[po+11] % 16) * 256 + b[po+12]) * 125
                    pmts  = mts_from_tck(ptck)
                    if (pmts >= 1600 && pmts <= 8000) {
                        ptim = sprintf("CL%d-%d-%d-%d", cyc(ptaa,ptck), cyc(ptrcd,ptck), cyc(ptrp,ptck), cyc(ptras,ptck))
                        printf "%s\tXMP %s Profile %d\t%d MT/s\t%s\t%.2f V\t%d\n", \
                            lbl, xver, p, pmts, ptim, pv, pmts >> prof_out
                    }
                }
            }
        } else if (dt == 18 && n >= 560) {
            # ---- DDR5 (JEDEC JESD400-5) ----
            ranks = (int(b[234] / 8) % 8) + 1
            iw    = int(b[6] / 32) % 8
            dw    = 4 * (2 ^ iw)
            org   = sprintf("%dRx%d", ranks, dw)
            tck   = u16le(20)
            taa   = u16le(30)
            trcd  = u16le(32)
            trp   = u16le(34)
            tras  = u16le(36)
            base_mts = mts_from_tck(tck)
            base_tim = sprintf("CL%d-%d-%d-%d", cyc(taa,tck), cyc(trcd,tck), cyc(trp,tck), cyc(tras,tck))
            base_v   = "1.10 V"
            mod_brand = jedec_name(b[512], b[513])
            if (b[515] != 0 || b[516] != 0)
                mdate = sprintf("20%02d-W%02d", bcd(b[515]), bcd(b[516]))
            ser = sprintf("%02X%02X%02X%02X", b[517], b[518], b[519], b[520])
            pn  = ascii_str(521, 30)
            die_brand = jedec_name(b[552], b[553])

            # XMP 3.0 (header at 640, magic 0x0C 0x4A, profiles at 704 / 768 / 832)
            if (n >= 768 && b[640] == 12 && b[641] == 74) {
                xver = sprintf("%d.%d", int(b[642]/16), b[642]%16)
                xen  = b[643]
                for (p=1; p<=3; p++) {
                    if (int(xen / (2^(p-1))) % 2 == 0) continue
                    po = 704 + (p - 1) * 64
                    if (po + 22 > n) continue
                    ptck  = u16le(po + 5)
                    ptaa  = u16le(po + 13)
                    ptrcd = u16le(po + 15)
                    ptrp  = u16le(po + 17)
                    ptras = u16le(po + 19)
                    pmts  = mts_from_tck(ptck)
                    pname = ascii_str(654 + (p - 1) * 16, 16)
                    plbl  = (pname != "-" ? sprintf("XMP %s P%d (%s)", xver, p, pname) : sprintf("XMP %s Profile %d", xver, p))
                    if (pmts >= 3200 && pmts <= 16000) {
                        ptim = sprintf("CL%d-%d-%d-%d", cyc(ptaa,ptck), cyc(ptrcd,ptck), cyc(ptrp,ptck), cyc(ptras,ptck))
                        pv   = ddr5_volt(b[po + 1])
                        printf "%s\t%s\t%d MT/s\t%s\t%s\t%d\n", \
                            lbl, plbl, pmts, ptim, pv, pmts >> prof_out
                    }
                }
            }

            # AMD EXPO (magic "EXPO" = 0x45 0x58 0x50 0x4F at 832 or 640)
            ebase = -1
            if (n >= 896 && b[832] == 69 && b[833] == 88 && b[834] == 80 && b[835] == 79) ebase = 832
            else if (n >= 704 && b[640] == 69 && b[641] == 88 && b[642] == 80 && b[643] == 79) ebase = 640
            if (ebase >= 0) {
                ever = sprintf("%d.%d", int(b[ebase+4]/16), b[ebase+4]%16)
                een  = b[ebase+5]
                for (p=1; p<=2; p++) {
                    # bits 0..1 = Profile 1 enable, bits 2..3 = Profile 2 enable
                    if (int(een / (4^(p-1))) % 4 == 0) continue
                    po = ebase + 6 + (p - 1) * 40
                    if (po + 16 > n) continue
                    pv    = ddr5_volt(b[po])
                    ptck  = u16le(po + 4)
                    ptaa  = u16le(po + 6)
                    ptrcd = u16le(po + 8)
                    ptrp  = u16le(po + 10)
                    ptras = u16le(po + 12)
                    pmts  = mts_from_tck(ptck)
                    if (pmts >= 3200 && pmts <= 16000) {
                        ptim = sprintf("CL%d-%d-%d-%d", cyc(ptaa,ptck), cyc(ptrcd,ptck), cyc(ptrp,ptck), cyc(ptras,ptck))
                        printf "%s\tAMD EXPO %s Profile %d\t%d MT/s\t%s\t%s\t%d\n", \
                            lbl, ever, p, pmts, ptim, pv, pmts >> prof_out
                    }
                }
            }
        } else if (dt == 11 && n >= 176) {
            # ---- DDR3 ----
            ranks = (int(b[7] / 8) % 8) + 1
            dw    = 4 * (2 ^ (b[7] % 8))
            org   = sprintf("%dRx%d", ranks, dw)
            mtb   = (b[11] > 0) ? (b[10] * 1000.0 / b[11]) : 125.0
            tck   = b[12] * mtb + s8(b[34])
            taa   = b[16] * mtb + s8(b[35])
            trcd  = b[18] * mtb + s8(b[36])
            trp   = b[20] * mtb + s8(b[37])
            tras  = ((b[21] % 16) * 256 + b[22]) * mtb
            base_mts = mts_from_tck(tck)
            base_tim = sprintf("CL%d-%d-%d-%d", cyc(taa,tck), cyc(trcd,tck), cyc(trp,tck), cyc(tras,tck))
            base_v   = (int(b[6] / 2) % 2 ? "1.35 V" : "1.50 V")
            mod_brand = jedec_name(b[117], b[118])
            if (b[120] != 0 || b[121] != 0)
                mdate = sprintf("20%02d-W%02d", bcd(b[120]), bcd(b[121]))
            ser = sprintf("%02X%02X%02X%02X", b[122], b[123], b[124], b[125])
            pn  = ascii_str(128, 18)
            die_brand = jedec_name(b[148], b[149])
            if (n >= 220 && b[176] == 12 && b[177] == 74) {
                xver = sprintf("%d.%d", int(b[179]/16), b[179]%16)
                pmtb = (b[181] > 0) ? (b[180] * 1000.0 / b[181]) : 125.0
                pv   = (int(b[185]/32) % 4) + (b[185] % 32) * 0.05
                ptck = b[186] * pmtb
                ptaa = b[187] * pmtb
                ptrcd = b[192] * pmtb
                ptrp  = b[191] * pmtb
                ptras = ((b[194] % 16) * 256 + b[195]) * pmtb
                pmts  = mts_from_tck(ptck)
                if (pmts >= 1066 && pmts <= 3600) {
                    ptim = sprintf("CL%d-%d-%d-%d", cyc(ptaa,ptck), cyc(ptrcd,ptck), cyc(ptrp,ptck), cyc(ptras,ptck))
                    printf "%s\tXMP %s Profile 1\t%d MT/s\t%s\t%.2f V\t%d\n", \
                        lbl, xver, pmts, ptim, pv, pmts >> prof_out
                }
            }
        }

        if (base_mts > 0) {
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d MT/s (%s)\t%s\n", \
                lbl, mtype, mod_brand, die_brand, org, pn, ser, mdate, base_mts, base_v, base_tim
        }
    }'
}

if [ -s "$SPD_FILES" ]; then
    while IFS= read -r _ef; do
        parse_raw_spd "$_ef" >> "$SPD_RAW_INFO"
    done < "$SPD_FILES"
fi

MAX_OC_MTS=0
MAX_OC_LABEL=''
HAS_SPD=0

if [ -s "$SPD_RAW_INFO" ]; then
    HAS_SPD=1
    t_head "SPD EEPROM (BASE JEDEC, DIE BRAND & TIMINGS)" \
        "BUS/ADDR" "TYPE" "BRAND" "DRAM DIE" "ORG" "PART NUMBER" "SERIAL" "MFG DATE" "BASE JEDEC" "BASE TIMINGS"
    while IFS="$TAB" read -r lbl mtyp mbrand dbrand org pn ser mdate bjed btim; do
        t_row "$lbl" "$mtyp" "$mbrand" "$dbrand" "$org" "$pn" "$ser" "$mdate" "$bjed" "$btim"
    done < "$SPD_RAW_INFO"
    t_note "DRAM DIE = actual silicon chip maker (Samsung / SK Hynix / Micron); BASE TIMINGS = CL-tRCD-tRP-tRAS at JEDEC base"
    t_end

    if [ -s "$SPD_PROFILES" ]; then
        t_head "XMP / EXPO OVERCLOCK PROFILES (SPD)" \
            "BUS/ADDR" "PROFILE" "OVERCLOCK FREQ" "TIMINGS (CL-RCD-RP-RAS)" "VOLTAGE" "STATUS"
        while IFS="$TAB" read -r lbl prof freq tim volt pmts; do
            _st="${CD}available${CR}"
            if [ "$DMI_CFG_MTS" -gt 0 ] && [ "$pmts" -gt 0 ] 2>/dev/null; then
                _diff=$((DMI_CFG_MTS - pmts))
                [ "$_diff" -lt 0 ] && _diff=$((-_diff))
                if [ "$_diff" -le 100 ]; then
                    _st="${CG}ACTIVE (matches ${DMI_CFG_MTS} MT/s)${CR}"
                elif [ "$DMI_CFG_MTS" -lt "$pmts" ]; then
                    _st="${CY}not enabled (running ${DMI_CFG_MTS} MT/s)${CR}"
                fi
            fi
            if [ "$pmts" -gt "$MAX_OC_MTS" ] 2>/dev/null; then
                MAX_OC_MTS="$pmts"
                MAX_OC_LABEL="$prof ($freq $tim)"
            fi
            t_row "$lbl" "$prof" "$freq" "$tim" "$volt" "$_st"
        done < "$SPD_PROFILES"
        t_end
    fi
fi

# Companion / fallback: decode-dimms (i2c-tools) when raw sysfs SPD was empty
if [ "$HAS_SPD" != "1" ]; then
    if [ "$OS_ROOT" = "1" ]; then
        try_cmd decode-dimms >/dev/null 2>&1 || true
    fi
    if have decode-dimms; then
        _spdout=$($SUDO decode-dimms 2>/dev/null || true)
        if printf '%s' "$_spdout" | grep -qE 'Fundamental Memory type|Memory type'; then
            HAS_SPD=1
            t_head "SPD EEPROM (decode-dimms)" "FIELD" "VALUE"
            printf '%s\n' "$_spdout" | awk '
                /^(Decoding EEPROM|Fundamental Memory type|Memory type|Module Manufacturer|DRAM Manufacturer|Part Number|Serial Number|Manufacturing Date|Maximum module speed|Size|Ranks|tCL|tRCD|tRP|tRAS|CAS Latencies|Supported CAS Latencies|Minimum CAS Latency|Module Configuration Type|XMP|EXPO|Extreme Memory Profile|Voltage)/ {
                    p = index($0, "  ")
                    k = $0; v = ""
                    if (p > 0) { k = substr($0, 1, p-1); v = substr($0, p) }
                    gsub(/^[ \t]+|[ \t]+$/, "", k); gsub(/^[ \t]+|[ \t]+$/, "", v)
                    print k "\t" v
                }' | while IFS="$TAB" read -r _k _v; do t_row "$_k" "$_v"; done
            t_end
        fi
    fi
fi

if [ "$HAS_SPD" != "1" ]; then
    note "SPD EEPROM not readable on this system (requires root + i2c/SMBus access, often hidden in VMs/laptops)"
    note "DMI/SMBIOS base vs configured frequency, brand, rank and serial are shown above"
    printf '\n'
fi

# ======================================================================
#  2. PRE-TEST HARDWARE ERROR HISTORY (EDAC & KERNEL LOG)
# ======================================================================
hdr "2. HARDWARE ERROR HISTORY (PRE-TEST)"

klog_mem_errors "$OS_TMP/klog_before"
KLOG_BEFORE=$(wc -l < "$OS_TMP/klog_before" | tr -d ' ')

t_open "RELIABILITY BASELINE"
if [ "$EDAC_MC" -gt 0 ]; then
    t_row "EDAC corrected errors (CE)"   "$EDAC_CE_BEFORE"
    t_row "EDAC uncorrected errors (UE)" "$EDAC_UE_BEFORE"
else
    t_row "EDAC hardware ECC counters"   "not available $CD(non-ECC RAM or no EDAC driver)$CR"
fi
t_row "Kernel log MCE / mem / OOM lines" "$KLOG_BEFORE"
t_note "uncorrected ECC or MCE lines before testing already indicate failing RAM or an unstable overclock"
t_end

if [ "$KLOG_BEFORE" -gt 0 ]; then
    t_head "EXISTING KERNEL MEMORY / MCE EVENTS (last 5)" "KERNEL LOG"
    tail -5 "$OS_TMP/klog_before" | while IFS= read -r _l; do t_row "$(trim "$_l")"; done
    t_end
fi

# ======================================================================
#  3. BUILD / SELECT MEMORY DIAGNOSTIC & LOAD ENGINE
# ======================================================================
# Target test allocation: MEM_PCT% of *available* RAM, leaving a safety floor
# so the kernel and live USB overlay never trigger the OOM killer.
AVAIL_MIB=$((memavail_kb / 1024))
TOTAL_MIB=$((memtotal_kb / 1024))
TEST_MIB=$((AVAIL_MIB * MEM_PCT / 100))
# Keep at least 256 MiB free when system has >512 MiB available
if [ "$AVAIL_MIB" -gt 512 ] && [ $((AVAIL_MIB - TEST_MIB)) -lt 256 ]; then
    TEST_MIB=$((AVAIL_MIB - 256))
fi
[ "$TEST_MIB" -lt 16 ] && TEST_MIB=16

MEM_BIN=''
ACTIVE_ENGINE=''
ENGINE_DESC=''

build_c_tester() {
    _cc=''
    for _c in cc gcc clang; do
        if have "$_c"; then _cc="$_c"; break; fi
    done
    [ -n "$_cc" ] || return 1

    cat > "$OS_TMP/osmemtest.c" <<'MEMEOF'
/*
 * online-script :: multi-threaded deep RAM tester, bandwidth/latency benchmark
 * and continuous-verify full memory load burn engine.
 * Pure C99 + POSIX pthreads (Linux & macOS).
 */
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#endif
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif

#define MAX_ERR_LOG 16

static volatile sig_atomic_t g_stop = 0;

static void on_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static inline uint64_t splitmix64(uint64_t x) {
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

static inline void mem_barrier(void) {
    __asm__ __volatile__("" ::: "memory");
}

static inline void flush_line(const void *p) {
#if defined(__x86_64__)
    __asm__ __volatile__("clflush (%0)" :: "r"(p) : "memory");
#else
    (void)p;
    mem_barrier();
#endif
}

typedef struct {
    size_t   offset_words;
    uint64_t expected;
    uint64_t actual;
} err_rec_t;

typedef struct {
    uint64_t *base;
    size_t    start;
    size_t    end;
    uint64_t  arg1;
    uint64_t  arg2;
    int       op;
    uint64_t  errors;
    int       nrec;
    err_rec_t recs[MAX_ERR_LOG];
} task_t;

static void record_err(task_t *t, size_t idx, uint64_t want, uint64_t got) {
    t->errors++;
    if (t->nrec < MAX_ERR_LOG) {
        t->recs[t->nrec].offset_words = idx;
        t->recs[t->nrec].expected = want;
        t->recs[t->nrec].actual = got;
        t->nrec++;
    }
}

enum {
    OP_FILL_ADDR = 1,
    OP_CHECK_ADDR,
    OP_FILL_CONST,
    OP_CHECK_CONST,
    OP_CHECK_AND_INV_FWD,
    OP_CHECK_AND_INV_REV,
    OP_FILL_WALK1,
    OP_CHECK_WALK1,
    OP_FILL_WALK0,
    OP_CHECK_WALK0,
    OP_BYTE_SUBWORD,
    OP_FILL_PRNG,
    OP_CHECK_INV_PRNG_FWD,
    OP_CHECK_PRNG_INV_REV,
    OP_FILL_MOD20,
    OP_CHECK_MOD20,
    OP_HAMMER_AGGRESSORS
};

static void *worker_fn(void *vp) {
    task_t *t = (task_t *)vp;
    volatile uint64_t *p = (volatile uint64_t *)t->base;
    size_t s = t->start, e = t->end;
    uint64_t a1 = t->arg1, a2 = t->arg2;
    size_t i;

    switch (t->op) {
    case OP_FILL_ADDR:
        for (i = s; i < e; i++) {
            uint64_t v = ((uint64_t)(uintptr_t)(t->base + i)) ^ a1;
            p[i] = a2 ? ~v : v;
        }
        break;
    case OP_CHECK_ADDR:
        for (i = s; i < e; i++) {
            uint64_t v = ((uint64_t)(uintptr_t)(t->base + i)) ^ a1;
            uint64_t w = a2 ? ~v : v;
            uint64_t g = p[i];
            if (g != w) record_err(t, i, w, g);
        }
        break;
    case OP_FILL_CONST:
        for (i = s; i < e; i++) p[i] = a1;
        break;
    case OP_CHECK_CONST:
        for (i = s; i < e; i++) {
            uint64_t g = p[i];
            if (g != a1) record_err(t, i, a1, g);
        }
        break;
    case OP_CHECK_AND_INV_FWD:
        for (i = s; i < e; i++) {
            uint64_t g = p[i];
            if (g != a1) record_err(t, i, a1, g);
            p[i] = ~a1;
        }
        break;
    case OP_CHECK_AND_INV_REV:
        for (i = e; i > s; i--) {
            size_t idx = i - 1;
            uint64_t g = p[idx];
            if (g != a1) record_err(t, idx, a1, g);
            p[idx] = ~a1;
        }
        break;
    case OP_FILL_WALK1:
        for (i = s; i < e; i++) p[i] = 1ULL << ((i + a1) & 63u);
        break;
    case OP_CHECK_WALK1:
        for (i = s; i < e; i++) {
            uint64_t w = 1ULL << ((i + a1) & 63u);
            uint64_t g = p[i];
            if (g != w) record_err(t, i, w, g);
        }
        break;
    case OP_FILL_WALK0:
        for (i = s; i < e; i++) p[i] = ~(1ULL << ((i + a1) & 63u));
        break;
    case OP_CHECK_WALK0:
        for (i = s; i < e; i++) {
            uint64_t w = ~(1ULL << ((i + a1) & 63u));
            uint64_t g = p[i];
            if (g != w) record_err(t, i, w, g);
        }
        break;
    case OP_BYTE_SUBWORD: {
        volatile uint8_t *bp = (volatile uint8_t *)(t->base + s);
        size_t nb = (e - s) * sizeof(uint64_t);
        for (i = 0; i < nb; i++) bp[i] = (uint8_t)((i * 37u + a1) & 0xFFu);
        mem_barrier();
        for (i = 0; i < nb; i++) {
            uint8_t w = (uint8_t)((i * 37u + a1) & 0xFFu);
            uint8_t g = bp[i];
            if (g != w) record_err(t, s + (i / 8), (uint64_t)w, (uint64_t)g);
        }
        volatile uint16_t *hp = (volatile uint16_t *)(t->base + s);
        size_t nh = (e - s) * (sizeof(uint64_t) / sizeof(uint16_t));
        for (i = 0; i < nh; i++) hp[i] = (uint16_t)((i * 257u + a1) & 0xFFFFu);
        mem_barrier();
        for (i = 0; i < nh; i++) {
            uint16_t w = (uint16_t)((i * 257u + a1) & 0xFFFFu);
            uint16_t g = hp[i];
            if (g != w) record_err(t, s + (i / 4), (uint64_t)w, (uint64_t)g);
        }
        break;
    }
    case OP_FILL_PRNG:
        for (i = s; i < e; i++) p[i] = splitmix64((uint64_t)i ^ a1);
        break;
    case OP_CHECK_INV_PRNG_FWD:
        for (i = s; i < e; i++) {
            uint64_t w = splitmix64((uint64_t)i ^ a1);
            uint64_t g = p[i];
            if (g != w) record_err(t, i, w, g);
            p[i] = ~w;
        }
        break;
    case OP_CHECK_PRNG_INV_REV:
        for (i = e; i > s; i--) {
            size_t idx = i - 1;
            uint64_t w = ~splitmix64((uint64_t)idx ^ a1);
            uint64_t g = p[idx];
            if (g != w) record_err(t, idx, w, g);
        }
        break;
    case OP_FILL_MOD20: {
        uint64_t pat = a1, inv = ~a1;
        size_t phase = (size_t)(a2 % 20);
        for (i = s; i < e; i++) p[i] = ((i % 20) == phase) ? pat : inv;
        break;
    }
    case OP_CHECK_MOD20: {
        uint64_t pat = a1, inv = ~a1;
        size_t phase = (size_t)(a2 % 20);
        for (i = s; i < e; i++) {
            uint64_t w = ((i % 20) == phase) ? pat : inv;
            uint64_t g = p[i];
            if (g != w) record_err(t, i, w, g);
        }
        break;
    }
    case OP_HAMMER_AGGRESSORS: {
        /* Double-sided row-hammer style reads with cacheline flushes across
         * 64 KiB and 128 KiB row strides inside this thread's slice. */
        size_t len = e - s;
        size_t strides[2] = { 8192u, 16384u }; /* 64 KiB, 128 KiB in u64 words */
        int si;
        uint64_t sink = 0;
        for (si = 0; si < 2; si++) {
            size_t st = strides[si];
            if (len < st * 3) continue;
            size_t max_pairs = (len / st) - 2;
            if (max_pairs > 64) max_pairs = 64;
            size_t step = ((len / st) - 2) / max_pairs;
            if (step < 1) step = 1;
            size_t b_idx;
            for (b_idx = 0; b_idx < (len / st) - 2; b_idx += step) {
                const volatile uint64_t *ag1 = p + s + b_idx * st;
                const volatile uint64_t *ag2 = p + s + (b_idx + 2) * st;
                int k;
                for (k = 0; k < 40000; k++) {
                    sink += *ag1 + *ag2;
                    flush_line((const void *)(uintptr_t)ag1);
                    flush_line((const void *)(uintptr_t)ag2);
                }
            }
        }
        if (sink == 0xDEADBEEFCAFEBABEULL) t->arg2 = sink;
        break;
    }
    default:
        break;
    }
    return NULL;
}

static uint64_t dispatch(uint64_t *buf, size_t nwords, int nthreads, int op,
                         uint64_t a1, uint64_t a2, const char *pass_name) {
    pthread_t *ths = (pthread_t *)calloc((size_t)nthreads, sizeof(pthread_t));
    task_t *tasks = (task_t *)calloc((size_t)nthreads, sizeof(task_t));
    if (!ths || !tasks) { free(ths); free(tasks); return 1; }
    int t;
    for (t = 0; t < nthreads; t++) {
        size_t st = (nwords * (size_t)t) / (size_t)nthreads;
        size_t en = (nwords * (size_t)(t + 1)) / (size_t)nthreads;
        tasks[t].base = buf;
        tasks[t].start = st;
        tasks[t].end = en;
        tasks[t].arg1 = a1;
        tasks[t].arg2 = a2;
        tasks[t].op = op;
        pthread_create(&ths[t], NULL, worker_fn, &tasks[t]);
    }
    uint64_t total_err = 0;
    int printed = 0;
    for (t = 0; t < nthreads; t++) {
        pthread_join(ths[t], NULL);
        total_err += tasks[t].errors;
        if (pass_name && tasks[t].nrec > 0) {
            int k;
            for (k = 0; k < tasks[t].nrec && printed < MAX_ERR_LOG; k++, printed++) {
                err_rec_t *r = &tasks[t].recs[k];
                printf("ERR %s 0x%zx 0x%016" PRIx64 " 0x%016" PRIx64 " 0x%016" PRIx64 "\n",
                       pass_name, r->offset_words * sizeof(uint64_t),
                       r->expected, r->actual, r->expected ^ r->actual);
            }
        }
    }
    free(ths);
    free(tasks);
    return total_err;
}

static uint64_t *alloc_buf(size_t *mib_inout, int *mlocked) {
    size_t mib = *mib_inout;
    void *mem = MAP_FAILED;
    while (mib >= 16) {
        size_t bytes = mib * 1024ULL * 1024ULL;
        mem = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (mem != MAP_FAILED) break;
        mib = (mib * 3) / 4;
    }
    if (mem == MAP_FAILED) return NULL;
    size_t bytes = mib * 1024ULL * 1024ULL;
    *mlocked = (mlock(mem, bytes) == 0) ? 1 : 0;
    *mib_inout = mib;
    return (uint64_t *)mem;
}

static uint64_t run_pass_2(uint64_t *buf, size_t nwords, int nthreads,
                           const char *name, int fill_op, int chk_op,
                           uint64_t a1, uint64_t a2, double bytes_mult) {
    double t0 = now_sec();
    if (fill_op) dispatch(buf, nwords, nthreads, fill_op, a1, a2, NULL);
    uint64_t errs = dispatch(buf, nwords, nthreads, chk_op, a1, a2, name);
    double dt = now_sec() - t0;
    if (dt < 1e-6) dt = 1e-6;
    double gb = ((double)nwords * 8.0 * bytes_mult) / 1e9;
    printf("PASS %s %" PRIu64 " %.2f %.2f\n", name, errs, dt, gb / dt);
    fflush(stdout);
    return errs;
}

/* ---- STREAM-like bandwidth + Sattolo random pointer-chase latency ---- */
typedef struct {
    double *a, *b, *c;
    size_t  start, end;
    int     mode; /* 0=copy, 1=scale, 2=add, 3=triad */
} stream_task_t;

static void *stream_worker(void *vp) {
    stream_task_t *st = (stream_task_t *)vp;
    double *a = st->a, *b = st->b, *c = st->c;
    size_t i, s = st->start, e = st->end;
    const double scalar = 3.0;
    switch (st->mode) {
    case 0: for (i = s; i < e; i++) c[i] = a[i]; break;
    case 1: for (i = s; i < e; i++) b[i] = scalar * c[i]; break;
    case 2: for (i = s; i < e; i++) c[i] = a[i] + b[i]; break;
    case 3: for (i = s; i < e; i++) a[i] = b[i] + scalar * c[i]; break;
    }
    return NULL;
}

static double run_stream_op(double *a, double *b, double *c, size_t n, int nt, int mode, int traffic_arrays) {
    pthread_t *ths = (pthread_t *)calloc((size_t)nt, sizeof(pthread_t));
    stream_task_t *ts = (stream_task_t *)calloc((size_t)nt, sizeof(stream_task_t));
    double best = 0.0;
    int r, t;
    for (r = 0; r < 5; r++) {
        double t0 = now_sec();
        for (t = 0; t < nt; t++) {
            ts[t].a = a; ts[t].b = b; ts[t].c = c;
            ts[t].start = (n * (size_t)t) / (size_t)nt;
            ts[t].end   = (n * (size_t)(t + 1)) / (size_t)nt;
            ts[t].mode  = mode;
            pthread_create(&ths[t], NULL, stream_worker, &ts[t]);
        }
        for (t = 0; t < nt; t++) pthread_join(ths[t], NULL);
        double dt = now_sec() - t0;
        if (dt > 1e-6) {
            double gbps = ((double)n * sizeof(double) * (double)traffic_arrays) / (dt * 1e9);
            if (gbps > best) best = gbps;
        }
    }
    free(ths);
    free(ts);
    return best;
}

static int do_bench(size_t mib, int nthreads) {
    if (mib > 512) mib = 512;
    if (mib < 24)  mib = 24;
    size_t per_arr_bytes = (mib / 3) * 1024ULL * 1024ULL;
    size_t n = per_arr_bytes / sizeof(double);
    double *a = (double *)mmap(NULL, per_arr_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    double *b = (double *)mmap(NULL, per_arr_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    double *c = (double *)mmap(NULL, per_arr_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (a == MAP_FAILED || b == MAP_FAILED || c == MAP_FAILED) return 2;
    size_t i;
    for (i = 0; i < n; i++) { a[i] = 1.0; b[i] = 2.0; c[i] = 0.0; }

    double copy  = run_stream_op(a, b, c, n, nthreads, 0, 2);
    double scale = run_stream_op(a, b, c, n, nthreads, 1, 2);
    double add   = run_stream_op(a, b, c, n, nthreads, 2, 3);
    double triad = run_stream_op(a, b, c, n, nthreads, 3, 3);

    munmap(a, per_arr_bytes);
    munmap(b, per_arr_bytes);
    munmap(c, per_arr_bytes);

    /* Random pointer-chase across 64-byte cache lines in a 128 MiB region
     * (clamped to mib) to defeat L3 cache and hardware prefetchers. */
    size_t lat_mib = (mib >= 128) ? 128 : mib;
    size_t lat_bytes = lat_mib * 1024ULL * 1024ULL;
    size_t nlines = lat_bytes / 64u;
    uint64_t *lines = (uint64_t *)mmap(NULL, lat_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    double lat_ns = 0.0;
    if (lines != MAP_FAILED && nlines > 1024) {
        uint32_t *perm = (uint32_t *)malloc(nlines * sizeof(uint32_t));
        if (perm) {
            for (i = 0; i < nlines; i++) perm[i] = (uint32_t)i;
            uint64_t rng = 0x123456789ABCDEF0ULL;
            for (i = nlines - 1; i > 0; i--) {
                rng = splitmix64(rng);
                size_t j = (size_t)(rng % (uint64_t)i);
                uint32_t tmp = perm[i]; perm[i] = perm[j]; perm[j] = tmp;
            }
            for (i = 0; i < nlines; i++) lines[i * 8] = (uint64_t)perm[i] * 8u;
            free(perm);

            uint64_t idx = 0;
            size_t hops = 10000000u;
            double t0 = now_sec();
            for (i = 0; i < hops; i++) idx = lines[idx];
            double dt = now_sec() - t0;
            if (idx == 0xFFFFFFFFFFFFFFFFULL) fprintf(stderr, " ");
            lat_ns = (dt * 1e9) / (double)hops;
        }
        munmap(lines, lat_bytes);
    }

    printf("BENCH copy %.2f\n", copy);
    printf("BENCH scale %.2f\n", scale);
    printf("BENCH add %.2f\n", add);
    printf("BENCH triad %.2f\n", triad);
    printf("BENCH latency %.1f\n", lat_ns);
    return 0;
}

/* ---- Sustained Full Memory Load + Continuous Verification ---- */
typedef struct {
    uint64_t *base;
    size_t    start;
    size_t    end;
    int       tid;
    double    deadline;
    uint64_t  rounds;
    uint64_t  bytes_moved;
    uint64_t  errors;
} burn_task_t;

static void *burn_worker(void *vp) {
    burn_task_t *bt = (burn_task_t *)vp;
    volatile uint64_t *p = (volatile uint64_t *)bt->base;
    size_t s = bt->start, e = bt->end, i;
    uint64_t seed = 0xA5A55A5AF0F00F0FULL ^ ((uint64_t)bt->tid * 0x9E3779B97F4A7C15ULL);
    while (!g_stop && now_sec() < bt->deadline) {
        uint64_t k = splitmix64(seed + bt->rounds);
        /* 1. Streaming write with round-unique PRNG XOR pattern */
        for (i = s; i < e; i++) {
            p[i] = ((uint64_t)i * 0x9E3779B97F4A7C15ULL) ^ k;
        }
        mem_barrier();
        if (g_stop || now_sec() >= bt->deadline) {
            bt->bytes_moved += (uint64_t)(e - s) * 8ULL;
            break;
        }
        /* 2. Streaming verify + in-place complement */
        for (i = s; i < e; i++) {
            uint64_t w = ((uint64_t)i * 0x9E3779B97F4A7C15ULL) ^ k;
            uint64_t g = p[i];
            if (g != w) bt->errors++;
            p[i] = ~w;
        }
        mem_barrier();
        /* 3. Reverse verify of complement (defeats directional cache bias) */
        for (i = e; i > s; i--) {
            size_t idx = i - 1;
            uint64_t w = ~(((uint64_t)idx * 0x9E3779B97F4A7C15ULL) ^ k);
            uint64_t g = p[idx];
            if (g != w) bt->errors++;
        }
        bt->bytes_moved += (uint64_t)(e - s) * 8ULL * 4ULL;
        bt->rounds++;
    }
    return NULL;
}

static int do_burn(size_t mib, int nthreads, int secs) {
    int mlocked = 0;
    uint64_t *buf = alloc_buf(&mib, &mlocked);
    if (!buf) { fprintf(stderr, "alloc failed\n"); return 3; }
    size_t nwords = (mib * 1024ULL * 1024ULL) / sizeof(uint64_t);

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    pthread_t *ths = (pthread_t *)calloc((size_t)nthreads, sizeof(pthread_t));
    burn_task_t *bt = (burn_task_t *)calloc((size_t)nthreads, sizeof(burn_task_t));
    double t0 = now_sec();
    double dl = t0 + (double)secs;
    int t;
    for (t = 0; t < nthreads; t++) {
        bt[t].base = buf;
        bt[t].start = (nwords * (size_t)t) / (size_t)nthreads;
        bt[t].end   = (nwords * (size_t)(t + 1)) / (size_t)nthreads;
        bt[t].tid   = t;
        bt[t].deadline = dl;
        pthread_create(&ths[t], NULL, burn_worker, &bt[t]);
    }
    uint64_t rounds = 0, moved = 0, errs = 0;
    for (t = 0; t < nthreads; t++) {
        pthread_join(ths[t], NULL);
        rounds += bt[t].rounds;
        moved  += bt[t].bytes_moved;
        errs   += bt[t].errors;
    }
    double dt = now_sec() - t0;
    if (dt < 1e-6) dt = 1e-6;
    printf("BURN mib=%zu mlocked=%d rounds=%" PRIu64 " moved_gb=%.1f gbps=%.2f errors=%" PRIu64 "\n",
           mib, mlocked, rounds, (double)moved / 1e9, ((double)moved / 1e9) / dt, errs);
    free(ths);
    free(bt);
    munmap(buf, mib * 1024ULL * 1024ULL);
    return errs ? 1 : 0;
}

static int do_test(size_t mib, int nthreads, int passes, int fade_sec, int quick) {
    int mlocked = 0;
    uint64_t *buf = alloc_buf(&mib, &mlocked);
    if (!buf) { fprintf(stderr, "alloc failed\n"); return 3; }
    size_t nwords = (mib * 1024ULL * 1024ULL) / sizeof(uint64_t);
    printf("ALLOC %zu %d %d\n", mib, mlocked, nthreads);
    fflush(stdout);

    uint64_t total = 0;
    int p;
    for (p = 0; p < passes; p++) {
        uint64_t salt = splitmix64(0x517CC1B727220A95ULL + (uint64_t)p);
        total += run_pass_2(buf, nwords, nthreads, "address-own",
                            OP_FILL_ADDR, OP_CHECK_ADDR, salt, 0, 2.0);
        if (!quick) {
            total += run_pass_2(buf, nwords, nthreads, "address-inv",
                                OP_FILL_ADDR, OP_CHECK_ADDR, salt, 1, 2.0);
            total += run_pass_2(buf, nwords, nthreads, "solid-zeros",
                                OP_FILL_CONST, OP_CHECK_CONST, 0x0000000000000000ULL, 0, 2.0);
            total += run_pass_2(buf, nwords, nthreads, "solid-ones",
                                OP_FILL_CONST, OP_CHECK_CONST, 0xFFFFFFFFFFFFFFFFULL, 0, 2.0);
        }
        /* Moving inversions: fill 0x55 -> check 0x55 & invert to 0xAA (fwd)
         * -> check 0xAA & invert to 0x55 (rev) -> check 0x55 */
        total += run_pass_2(buf, nwords, nthreads, "checkerboard-55-inv",
                            OP_FILL_CONST, OP_CHECK_AND_INV_FWD, 0x5555555555555555ULL, 0, 3.0);
        total += run_pass_2(buf, nwords, nthreads, "checkerboard-AA-inv",
                            0, OP_CHECK_AND_INV_REV, 0xAAAAAAAAAAAAAAAAULL, 0, 2.0);
        total += run_pass_2(buf, nwords, nthreads, "checkerboard-55-chk",
                            0, OP_CHECK_CONST, 0x5555555555555555ULL, 0, 1.0);
        if (!quick) {
            total += run_pass_2(buf, nwords, nthreads, "walking-ones",
                                OP_FILL_WALK1, OP_CHECK_WALK1, (uint64_t)p, 0, 2.0);
            total += run_pass_2(buf, nwords, nthreads, "walking-zeros",
                                OP_FILL_WALK0, OP_CHECK_WALK0, (uint64_t)p, 0, 2.0);
            total += run_pass_2(buf, nwords, nthreads, "byte-subword",
                                0, OP_BYTE_SUBWORD, (uint64_t)(p + 17), 0, 4.0);
        }
        /* PRNG moving inversion forward + reverse */
        total += run_pass_2(buf, nwords, nthreads, "prng-movinv-fwd",
                            OP_FILL_PRNG, OP_CHECK_INV_PRNG_FWD, salt ^ 0x13579BDF2468ACE0ULL, 0, 3.0);
        total += run_pass_2(buf, nwords, nthreads, "prng-movinv-rev",
                            0, OP_CHECK_PRNG_INV_REV, salt ^ 0x13579BDF2468ACE0ULL, 0, 1.0);
        if (!quick) {
            total += run_pass_2(buf, nwords, nthreads, "modulo-20",
                                OP_FILL_MOD20, OP_CHECK_MOD20, 0xA5A55A5AA5A55A5AULL, (uint64_t)p, 2.0);
        }
        /* Row-hammer disturbance + bit-fade retention dwell */
        {
            double t0 = now_sec();
            uint64_t rpat = 0x55AA55AA55AA55AAULL ^ salt;
            dispatch(buf, nwords, nthreads, OP_FILL_CONST, rpat, 0, NULL);
            dispatch(buf, nwords, nthreads, OP_HAMMER_AGGRESSORS, 0, 0, NULL);
            if (fade_sec > 0) sleep((unsigned int)fade_sec);
            uint64_t rerr = dispatch(buf, nwords, nthreads, OP_CHECK_CONST, rpat, 0, "rowhammer-fade");
            double dt = now_sec() - t0;
            if (dt < 1e-6) dt = 1e-6;
            double gb = ((double)nwords * 8.0 * 2.0) / 1e9;
            printf("PASS rowhammer-fade %" PRIu64 " %.2f %.2f\n", rerr, dt, gb / dt);
            fflush(stdout);
            total += rerr;
        }
    }

    printf("TOTAL_ERR %" PRIu64 "\n", total);
    munmap(buf, mib * 1024ULL * 1024ULL);
    return total ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    if (strcmp(argv[1], "--test") == 0) {
        size_t mib = (argc > 2) ? (size_t)strtoull(argv[2], NULL, 10) : 256;
        int nt     = (argc > 3) ? atoi(argv[3]) : 1;
        int passes = (argc > 4) ? atoi(argv[4]) : 1;
        int fade   = (argc > 5) ? atoi(argv[5]) : 5;
        int quick  = (argc > 6 && strcmp(argv[6], "--quick") == 0) ? 1 : 0;
        if (nt < 1) nt = 1;
        if (passes < 1) passes = 1;
        return do_test(mib, nt, passes, fade, quick);
    }
    if (strcmp(argv[1], "--bench") == 0) {
        size_t mib = (argc > 2) ? (size_t)strtoull(argv[2], NULL, 10) : 256;
        int nt     = (argc > 3) ? atoi(argv[3]) : 1;
        if (nt < 1) nt = 1;
        return do_bench(mib, nt);
    }
    if (strcmp(argv[1], "--burn") == 0) {
        size_t mib  = (argc > 2) ? (size_t)strtoull(argv[2], NULL, 10) : 256;
        int nt      = (argc > 3) ? atoi(argv[3]) : 1;
        int secs    = (argc > 4) ? atoi(argv[4]) : 60;
        if (nt < 1) nt = 1;
        if (secs < 1) secs = 1;
        return do_burn(mib, nt, secs);
    }
    return 2;
}
MEMEOF

    step "compiling multi-threaded C memory tester with $_cc"
    if "$_cc" -O2 -pthread -Wall -Wextra -o "$OS_TMP/osmemtest" "$OS_TMP/osmemtest.c" \
        >"$OS_TMP/cc.log" 2>&1 && [ -x "$OS_TMP/osmemtest" ]; then
        MEM_BIN="$OS_TMP/osmemtest"
        ACTIVE_ENGINE="c"
        ENGINE_DESC="built-in multi-threaded C tester ($_cc, $THREADS threads, 12 patterns + row-hammer + burn)"
        return 0
    fi
    warn "$_cc could not build the memory tester - falling back"
    head -3 "$OS_TMP/cc.log" 2>/dev/null | while IFS= read -r _l; do note "$_l"; done
    return 1
}

select_engine() {
    case "$ENGINE" in
        c)
            build_c_tester && return 0 ;;
        memtester)
            if ensure_cmd memtester; then
                ACTIVE_ENGINE="memtester"
                ENGINE_DESC="memtester (single-threaded userspace pattern suite)"
                return 0
            fi ;;
        python)
            if have python3; then
                ACTIVE_ENGINE="python"
                ENGINE_DESC="python3 byte-pattern memory verifier"
                return 0
            fi ;;
        stress-ng)
            if ensure_cmd stress-ng; then
                ACTIVE_ENGINE="stress-ng"
                ENGINE_DESC="stress-ng --vm --verify"
                return 0
            fi ;;
        *)
            if build_c_tester; then return 0; fi
            if try_cmd memtester; then
                ACTIVE_ENGINE="memtester"
                ENGINE_DESC="memtester (userspace pattern suite; install gcc for multi-threaded C engine)"
                return 0
            fi
            if have python3; then
                ACTIVE_ENGINE="python"
                ENGINE_DESC="python3 byte-pattern verifier (fallback; install gcc or memtester for deeper testing)"
                return 0
            fi
            if ensure_cmd stress-ng; then
                ACTIVE_ENGINE="stress-ng"
                ENGINE_DESC="stress-ng --vm --verify (fallback)"
                return 0
            fi ;;
    esac
    return 1
}

select_engine || true

t_open "TEST PLAN"
t_row "Memory to test"    "${TEST_MIB} MiB  (${MEM_PCT}% of ${AVAIL_MIB} MiB available / ${TOTAL_MIB} MiB total)"
t_row "Worker threads"    "$THREADS  (of $NPROC logical CPUs)"
t_row "Pattern passes"    "${PASSES} cycle(s) cold  (+${FADE}s bit-fade retention dwell)"
if [ "$MEM_LOAD" = "1" ]; then
    t_row "Full load soak" "${DURATION}s sustained bandwidth + verify  (+${BASELINE}s idle baseline + hot re-verify)"
else
    t_row "Full load soak" "skipped (MEM_LOAD=0)"
fi
t_row "Diagnostic engine" "$(dv "$ENGINE_DESC" 'none available')"
t_row "DIMM temp sensors" "$([ "$DIMM_SENSOR_CNT" -gt 0 ] && echo "$DIMM_SENSOR_CNT sensor(s)" || echo 'none')"
t_row "CPU / IMC sensor"  "$(dv "$CPU_TEMP_LABEL" 'none')"
t_end

# ======================================================================
#  4. EXTENSIVE RAM PATTERN & INTEGRITY TEST (COLD)
# ======================================================================
hdr "3. EXTENSIVE RAM INTEGRITY TEST (COLD)"

COLD_TESTED_MIB=0
COLD_MLOCKED='-'
COLD_ERR=''
COLD_PASS_COUNT=0

run_python_pattern_test() { # $1 = mib  $2 = outfile
    python3 - "$1" <<'PYEOF' > "$2" 2>&1
import sys, time
mib = max(16, min(int(sys.argv[1]), 2048))
n = mib * 1024 * 1024
print(f"ALLOC {mib} 0 1")
buf = bytearray(n)
total = 0
tests = [
    ("solid-zeros",     0x00),
    ("solid-ones",      0xFF),
    ("checkerboard-55", 0x55),
    ("checkerboard-AA", 0xAA),
]
for name, val in tests:
    t0 = time.monotonic()
    chunk = bytes([val]) * (1024 * 1024)
    for off in range(0, n, len(chunk)):
        buf[off:off+len(chunk)] = chunk
    errs = 0
    for off in range(0, n, len(chunk)):
        if buf[off:off+len(chunk)] != chunk:
            errs += 1
    dt = max(time.monotonic() - t0, 1e-6)
    gbps = (n * 2 / 1e9) / dt
    print(f"PASS {name} {errs} {dt:.2f} {gbps:.2f}")
    total += errs
print(f"TOTAL_ERR {total}")
sys.exit(1 if total else 0)
PYEOF
}

if [ "$ACTIVE_ENGINE" = "c" ]; then
    step "running 12-pass cold pattern test on ${TEST_MIB} MiB across $THREADS thread(s) (bit-fade ${FADE}s)"
    "$MEM_BIN" --test "$TEST_MIB" "$THREADS" "$PASSES" "$FADE" > "$OS_TMP/cold.out" 2>"$OS_TMP/cold.err" || true
    COLD_TESTED_MIB=$(awk '/^ALLOC /{print $2; exit}' "$OS_TMP/cold.out")
    _ml=$(awk '/^ALLOC /{print $3; exit}' "$OS_TMP/cold.out")
    [ "$_ml" = "1" ] && COLD_MLOCKED="yes (pinned in physical RAM)" || COLD_MLOCKED="no (unpinned; swap-free if RAM suffices)"
    COLD_ERR=$(awk '/^TOTAL_ERR /{print $2; exit}' "$OS_TMP/cold.out")
    [ -z "$COLD_ERR" ] && COLD_ERR='?'

    if grep -q '^PASS ' "$OS_TMP/cold.out"; then
        t_head "COLD PATTERN TEST RESULTS (${COLD_TESTED_MIB:-$TEST_MIB} MiB, mlock: $COLD_MLOCKED)" \
            "TEST PASS" "ERRORS" "TIME" "THROUGHPUT" "STATUS"
        awk '/^PASS /{ printf "%s\t%s\t%s\t%s\n", $2, $3, $4, $5 }' "$OS_TMP/cold.out" | \
        while IFS="$TAB" read -r _pn _pe _pt _pg; do
            if [ "$_pe" = "0" ]; then
                _ps="${CG}PASS${CR}"
            else
                _ps="${CE}FAIL (${_pe} mismatch)${CR}"
            fi
            t_row "$_pn" "$_pe" "${_pt}s" "${_pg} GB/s" "$_ps"
        done
        t_end
        COLD_PASS_COUNT=$(grep -c '^PASS ' "$OS_TMP/cold.out" 2>/dev/null || echo 0)
    fi

    if grep -q '^ERR ' "$OS_TMP/cold.out"; then
        t_head "FIRST BIT ERRORS DETECTED (COLD)" "PASS" "BYTE OFFSET" "EXPECTED" "ACTUAL" "XOR (BAD BITS)"
        awk '/^ERR /{ printf "%s\t%s\t%s\t%s\t%s\n", $2, $3, $4, $5, $6 }' "$OS_TMP/cold.out" | \
        while IFS="$TAB" read -r _ep _eo _ew _eg _ex; do
            t_row "$_ep" "$_eo" "$_ew" "$_eg" "${CE}$_ex${CR}"
        done
        t_end
    fi

elif [ "$ACTIVE_ENGINE" = "memtester" ]; then
    step "running memtester on ${TEST_MIB} MiB ($PASSES pass(es))"
    $SUDO memtester "${TEST_MIB}M" "$PASSES" > "$OS_TMP/cold.out" 2>&1
    _mrc=$?
    COLD_TESTED_MIB="$TEST_MIB"
    COLD_ERR=$(grep -ciE 'FAILURE|ERROR' "$OS_TMP/cold.out" 2>/dev/null || echo 0)
    [ "$_mrc" != "0" ] && [ "$COLD_ERR" = "0" ] && COLD_ERR=1
    t_head "COLD PATTERN TEST RESULTS (memtester, ${TEST_MIB} MiB)" "TEST PASS" "STATUS"
    tr '\r' '\n' < "$OS_TMP/cold.out" | awk -F: '
        /: *(ok|FAILURE)/ {
            k=$1; v=$2; gsub(/^[ \t]+|[ \t]+$/, "", k); gsub(/^[ \t]+|[ \t]+$/, "", v)
            if (k != "") print k "\t" v
        }' | while IFS="$TAB" read -r _k _v; do
            case "$_v" in
                ok*) t_row "$_k" "${CG}PASS${CR}" ;;
                *)   t_row "$_k" "${CE}$_v${CR}" ;;
            esac
        done
    t_end
    COLD_PASS_COUNT=$(tr '\r' '\n' < "$OS_TMP/cold.out" | grep -cE ': *(ok|FAILURE)' 2>/dev/null || echo 0)

elif [ "$ACTIVE_ENGINE" = "python" ]; then
    step "running python3 byte-pattern verifier on ${TEST_MIB} MiB"
    run_python_pattern_test "$TEST_MIB" "$OS_TMP/cold.out" || true
    COLD_TESTED_MIB=$(awk '/^ALLOC /{print $2; exit}' "$OS_TMP/cold.out")
    COLD_ERR=$(awk '/^TOTAL_ERR /{print $2; exit}' "$OS_TMP/cold.out")
    [ -z "$COLD_ERR" ] && COLD_ERR='?'
    t_head "COLD PATTERN TEST RESULTS (python3, ${COLD_TESTED_MIB:-$TEST_MIB} MiB)" "TEST PASS" "ERRORS" "TIME" "THROUGHPUT" "STATUS"
    awk '/^PASS /{ printf "%s\t%s\t%s\t%s\n", $2, $3, $4, $5 }' "$OS_TMP/cold.out" | \
    while IFS="$TAB" read -r _pn _pe _pt _pg; do
        _ps=$([ "$_pe" = "0" ] && printf '%sPASS%s' "$CG" "$CR" || printf '%sFAIL%s' "$CE" "$CR")
        t_row "$_pn" "$_pe" "${_pt}s" "${_pg} GB/s" "$_ps"
    done
    t_end
    COLD_PASS_COUNT=$(grep -c '^PASS ' "$OS_TMP/cold.out" 2>/dev/null || echo 0)

elif [ "$ACTIVE_ENGINE" = "stress-ng" ]; then
    step "running stress-ng --vm --verify on ${MEM_PCT}% of available RAM (30s)"
    stress-ng --vm "$THREADS" --vm-bytes "${MEM_PCT}%" --vm-method all --verify --timeout 30s \
        > "$OS_TMP/cold.out" 2>&1
    _src=$?
    COLD_TESTED_MIB="$TEST_MIB"
    COLD_ERR=$([ "$_src" = "0" ] && echo 0 || echo 1)
    t_open "COLD PATTERN TEST (stress-ng --verify)"
    t_row "Coverage" "${MEM_PCT}% of RAM across $THREADS workers"
    t_row "Result"   "$([ "$_src" = "0" ] && printf '%sPASS (0 verification errors)%s' "$CG" "$CR" || printf '%sFAIL (exit %s)%s' "$CE" "$_src" "$CR")"
    t_end
    COLD_PASS_COUNT=1
else
    warn "no C compiler, memtester, python3, or stress-ng available - cannot run pattern test"
    note "install gcc or memtester:  sudo apt-get install -y gcc memtester"
fi

# ======================================================================
#  5. MEMORY BANDWIDTH & RANDOM LATENCY BENCHMARK
# ======================================================================
BENCH_TRIAD=''
BENCH_LAT=''
if [ "$ACTIVE_ENGINE" = "c" ]; then
    hdr "4. MEMORY BANDWIDTH & LATENCY BENCHMARK"
    step "measuring multi-threaded STREAM bandwidth (Copy/Scale/Add/Triad) & random DRAM latency"
    "$MEM_BIN" --bench "$TEST_MIB" "$THREADS" > "$OS_TMP/bench.out" 2>/dev/null || true
    if [ -s "$OS_TMP/bench.out" ]; then
        _bcopy=$(awk '/^BENCH copy /{print $3}' "$OS_TMP/bench.out")
        _bscale=$(awk '/^BENCH scale /{print $3}' "$OS_TMP/bench.out")
        _badd=$(awk '/^BENCH add /{print $3}' "$OS_TMP/bench.out")
        BENCH_TRIAD=$(awk '/^BENCH triad /{print $3}' "$OS_TMP/bench.out")
        BENCH_LAT=$(awk '/^BENCH latency /{print $3}' "$OS_TMP/bench.out")

        t_open "BANDWIDTH & LATENCY (MULTI-THREADED)"
        t_row "Copy bandwidth"   "$(dv "$_bcopy") GB/s"
        t_row "Scale bandwidth"  "$(dv "$_bscale") GB/s"
        t_row "Add bandwidth"    "$(dv "$_badd") GB/s"
        t_row "Triad bandwidth"  "$(dv "$BENCH_TRIAD") GB/s"
        t_row "Random access latency" "$(dv "$BENCH_LAT") ns  $CD(cache-defeating pointer chase)$CR"
        if [ "$DMI_CFG_MTS" -gt 0 ] && [ -n "$BENCH_TRIAD" ]; then
            # 1 channel = 8 bytes/transfer (DDR3/DDR4/DDR5 DIMM = 64-bit)
            _ch=1
            [ "$DIMM_USED" -ge 2 ] && _ch=2
            [ "$DIMM_USED" -ge 4 ] && _ch=2
            _theo=$(awk -v m="$DMI_CFG_MTS" -v c="$_ch" 'BEGIN{ printf "%.1f", (m * 8 * c) / 1000.0 }')
            _eff=$(awk -v b="$BENCH_TRIAD" -v t="$_theo" 'BEGIN{ if (t>0) printf "%.0f", (b*100)/t; else print 0 }')
            t_row "Theoretical peak (${_ch}-ch @ ${DMI_CFG_MTS} MT/s)" "${_theo} GB/s  (achieved ${_eff}%)"
        fi
        t_note "dual-channel DDR4-3200 typically achieves ~35-46 GB/s; DDR5-6000 ~65-85 GB/s; latency ~55-95 ns"
        t_end
    fi
fi

# ======================================================================
#  6. FULL MEMORY LOAD TEST (SUSTAINED SOAK + LIVE TELEMETRY)
# ======================================================================
BURN_SUMMARY=''
BURN_ERR=''
HOT_ERR=''
THR_DELTA=0
LOAD_ENGINE_USED=''

DIMM_LOG="$OS_TMP/dimm.log"
BDIMM_LOG="$OS_TMP/bdimm.log"
TEMP_LOG="$OS_TMP/temp.log"
BTEMP_LOG="$OS_TMP/btemp.log"
FREQ_LOG="$OS_TMP/freq.log"
BFREQ_LOG="$OS_TMP/bfreq.log"
PWR_LOG="$OS_TMP/pwr.log"
BPWR_LOG="$OS_TMP/bpwr.log"
RAM_LOG="$OS_TMP/ram.log"
BRAM_LOG="$OS_TMP/bram.log"
: > "$DIMM_LOG"; : > "$BDIMM_LOG"; : > "$TEMP_LOG"; : > "$BTEMP_LOG"
: > "$FREQ_LOG"; : > "$BFREQ_LOG"; : > "$PWR_LOG";  : > "$BPWR_LOG"
: > "$RAM_LOG";  : > "$BRAM_LOG"

sample_once() { # $1=dimmlog $2=templog $3=freqlog $4=pwrlog $5=ramlog
    _dt=$(dimm_max_temp_mc); [ -n "$_dt" ] && printf '%s\n' "$_dt" >> "$1"
    _ct=$(cpu_temp_mc);      [ -n "$_ct" ] && printf '%s\n' "$_ct" >> "$2"
    _cf=$(cpu_freq_khz);     [ -n "$_cf" ] && printf '%s\n' "$_cf" >> "$3"
    _ru=$(mem_used_pct);     [ -n "$_ru" ] && printf '%s\n' "$_ru" >> "$5"
    if [ -n "$RAPL_PATH" ]; then
        _e=$(rapl_uj)
        if [ -n "$_e" ] && [ -n "$PREV_UJ" ]; then
            _d=$((_e - PREV_UJ))
            if [ "$_d" -ge 0 ]; then
                awk -v d="$_d" -v i="$INTERVAL" 'BEGIN{ printf "%d\n", d/i/1000 }' >> "$4"
            fi
        fi
        PREV_UJ="$_e"
    fi
}

monitor_load() { # $1=endtime $2=show_progress
    PREV_UJ=''
    _n=0
    while [ ! -f "$OS_TMP/stop" ]; do
        _now=$(date +%s)
        [ "$_now" -ge "$1" ] && break
        sample_once "$DIMM_LOG" "$TEMP_LOG" "$FREQ_LOG" "$PWR_LOG" "$RAM_LOG"
        _n=$((_n + 1))
        if [ "$2" = "1" ] && [ $((_n % 5)) = 0 ]; then
            _dc='-'; _tc='-'; _wc='-'; _rc='-'
            _dl=$(tail -1 "$DIMM_LOG" 2>/dev/null); [ -n "$_dl" ] && _dc=$(awk -v v="$_dl" 'BEGIN{printf "%.1f C", v/1000}')
            _tl=$(tail -1 "$TEMP_LOG" 2>/dev/null); [ -n "$_tl" ] && _tc=$(awk -v v="$_tl" 'BEGIN{printf "%.1f C", v/1000}')
            _wl=$(tail -1 "$PWR_LOG"  2>/dev/null); [ -n "$_wl" ] && _wc=$(awk -v v="$_wl" 'BEGIN{printf "%.1f W", v/1000}')
            _rl=$(tail -1 "$RAM_LOG"  2>/dev/null); [ -n "$_rl" ] && _rc="${_rl}%"
            # shellcheck disable=SC2046
            set -- $(edac_totals)
            printf '%s  [%3ds/%ds]  ram %-5s  dimm %-9s  cpu %-9s  pwr %-8s  edac %s/%s%s\n' \
                "$CD" "$((_n * INTERVAL))" "$DURATION" "$_rc" "$_dc" "$_tc" "$_wc" "$2" "$3" "$CR"
        fi
        sleep "$INTERVAL"
    done
}

start_mem_load() { # $1 = duration
    rm -f "$OS_TMP/stop"
    if [ "$ACTIVE_ENGINE" = "c" ] && [ -x "$MEM_BIN" ]; then
        LOAD_ENGINE_USED="built-in C continuous-verify burn ($THREADS threads, ${TEST_MIB} MiB)"
        ( "$MEM_BIN" --burn "$TEST_MIB" "$THREADS" "$1" > "$OS_TMP/burn.out" 2>"$OS_TMP/burn.err" ) &
        LOAD_PIDS="$!"
    elif try_cmd stress-ng; then
        LOAD_ENGINE_USED="stress-ng --vm $THREADS --vm-bytes ${MEM_PCT}% --verify"
        ( stress-ng --vm "$THREADS" --vm-bytes "${MEM_PCT}%" --vm-method all --verify \
            --timeout "${1}s" --metrics-brief > "$OS_TMP/burn.out" 2>&1 ) &
        LOAD_PIDS="$!"
    elif have python3; then
        LOAD_ENGINE_USED="python3 sustained memory churn (${TEST_MIB} MiB)"
        ( python3 - "$TEST_MIB" "$1" <<'PYB' > "$OS_TMP/burn.out" 2>&1
import sys, time
mib = max(16, min(int(sys.argv[1]), 2048))
secs = int(sys.argv[2])
n = mib * 1024 * 1024
buf = bytearray(n)
end = time.monotonic() + secs
rounds = 0; errs = 0
while time.monotonic() < end:
    pat = (rounds * 37 + 0x55) & 0xFF
    chunk = bytes([pat]) * (1024 * 1024)
    for off in range(0, n, len(chunk)):
        if time.monotonic() >= end: break
        buf[off:off+len(chunk)] = chunk
    for off in range(0, n, len(chunk)):
        if time.monotonic() >= end: break
        if buf[off:off+len(chunk)] != chunk: errs += 1
    rounds += 1
print(f"BURN mib={mib} mlocked=0 rounds={rounds} moved_gb={rounds*n*2/1e9:.1f} gbps=0.0 errors={errs}")
PYB
        ) &
        LOAD_PIDS="$!"
    else
        LOAD_ENGINE_USED="awk memory busy loop x $THREADS (lightweight fallback)"
        _i=0
        while [ "$_i" -lt "$THREADS" ]; do
            ( while [ ! -f "$OS_TMP/stop" ]; do
                  awk 'BEGIN{ for(j=0;j<200000;j++) a[j]=j*3; s=0; for(j=0;j<200000;j++) s+=a[j]; exit }'
              done ) &
            LOAD_PIDS="$LOAD_PIDS $!"
            _i=$((_i + 1))
        done
    fi
}

if [ "$MEM_LOAD" = "1" ]; then
    hdr "5. FULL MEMORY LOAD TEST (${DURATION}s + ${BASELINE}s BASELINE)"

    # ---- 5a. idle baseline ----
    step "sampling idle baseline for ${BASELINE}s"
    _bend=$(( $(date +%s) + BASELINE ))
    PREV_UJ=''
    while [ "$(date +%s)" -lt "$_bend" ]; do
        sample_once "$BDIMM_LOG" "$BTEMP_LOG" "$BFREQ_LOG" "$BPWR_LOG" "$BRAM_LOG"
        sleep "$INTERVAL"
    done

    idle_dimm=$(stats_calc "$BDIMM_LOG" 1000 1 | awk '{print $3}')
    idle_temp=$(stats_calc "$BTEMP_LOG" 1000 1 | awk '{print $3}')
    idle_pwr=$(stats_calc  "$BPWR_LOG"  1000 1 | awk '{print $3}')
    idle_ram=$(stats_calc  "$BRAM_LOG"  1    0 | awk '{print $3}')

    t_head "IDLE BASELINE" "METRIC" "MIN" "MAX" "AVG" "MEDIAN" "SAMPLES"
    [ -s "$BDIMM_LOG" ] && stats_row "DIMM temperature" "$BDIMM_LOG" 1000 "C" 1
    [ -s "$BTEMP_LOG" ] && stats_row "CPU / IMC temp"   "$BTEMP_LOG" 1000 "C" 1
    [ -s "$BRAM_LOG"  ] && stats_row "RAM used"         "$BRAM_LOG"  1    "%" 0
    [ -s "$BFREQ_LOG" ] && stats_row "CPU clock"        "$BFREQ_LOG" 1000000 "GHz" 2
    [ -s "$BPWR_LOG"  ] && stats_row "Package power"    "$BPWR_LOG"  1000 "W" 1
    t_end

    # ---- 5b. sustained full memory load soak ----
    _thr_before=$(cpu_throttle_count)
    _lend=$(( $(date +%s) + DURATION ))
    start_mem_load "$DURATION"
    step "full memory load running ($LOAD_ENGINE_USED) for ${DURATION}s"
    monitor_load "$_lend" 1
    touch "$OS_TMP/stop"
    # Give burn process up to 3s to flush its summary cleanly before killing
    _w=0
    while [ "$_w" -lt 3 ]; do
        _alive=0
        for _pid in $LOAD_PIDS; do
            kill -0 "$_pid" 2>/dev/null && _alive=1
        done
        [ "$_alive" = "0" ] && break
        sleep 1
        _w=$((_w + 1))
    done
    [ -n "$LOAD_PIDS" ] && kill $LOAD_PIDS 2>/dev/null || true
    wait 2>/dev/null || true
    LOAD_PIDS=''
    rm -f "$OS_TMP/stop"
    _thr_after=$(cpu_throttle_count)
    THR_DELTA=$((_thr_after - _thr_before))

    if [ -s "$OS_TMP/burn.out" ] && grep -q '^BURN ' "$OS_TMP/burn.out"; then
        BURN_SUMMARY=$(grep '^BURN ' "$OS_TMP/burn.out" | tail -1)
        BURN_ERR=$(printf '%s' "$BURN_SUMMARY" | awk '{ for(i=1;i<=NF;i++) if($i~/^errors=/){sub(/^errors=/,"",$i); print $i; exit} }')
    elif [ -s "$OS_TMP/burn.out" ] && grep -qi 'fail\|error' "$OS_TMP/burn.out"; then
        BURN_ERR=1
    elif [ -n "$LOAD_ENGINE_USED" ]; then
        BURN_ERR=0
    fi

    printf '\n'
    t_head "UNDER FULL MEMORY LOAD (${DURATION}s)" "METRIC" "MIN" "MAX" "AVG" "MEDIAN" "SAMPLES"
    [ -s "$DIMM_LOG" ] && stats_row "DIMM temperature" "$DIMM_LOG" 1000 "C" 1
    [ -s "$TEMP_LOG" ] && stats_row "CPU / IMC temp"   "$TEMP_LOG" 1000 "C" 1
    [ -s "$RAM_LOG"  ] && stats_row "RAM used"         "$RAM_LOG"  1    "%" 0
    [ -s "$FREQ_LOG" ] && stats_row "CPU clock"        "$FREQ_LOG" 1000000 "GHz" 2
    [ -s "$PWR_LOG"  ] && stats_row "Package power"    "$PWR_LOG"  1000 "W" 1
    t_end

    # Heat soak (first quarter vs last quarter)
    dimm_soak='-'; cpu_soak='-'
    if [ -s "$DIMM_LOG" ]; then
        dimm_soak=$(awk '{a[++n]=$1} END{
            if (n < 8) { print "-"; exit }
            q = int(n/4); s1=0; s2=0
            for (i=1;i<=q;i++) s1 += a[i]
            for (i=n-q+1;i<=n;i++) s2 += a[i]
            printf "%.1f C -> %.1f C  (drift %+.1f C)", s1/q/1000, s2/q/1000, (s2/q - s1/q)/1000
        }' "$DIMM_LOG")
    fi
    if [ -s "$TEMP_LOG" ]; then
        cpu_soak=$(awk '{a[++n]=$1} END{
            if (n < 8) { print "-"; exit }
            q = int(n/4); s1=0; s2=0
            for (i=1;i<=q;i++) s1 += a[i]
            for (i=n-q+1;i<=n;i++) s2 += a[i]
            printf "%.1f C -> %.1f C  (drift %+.1f C)", s1/q/1000, s2/q/1000, (s2/q - s1/q)/1000
        }' "$TEMP_LOG")
    fi

    t_open "LOAD SOAK SUMMARY"
    t_row "Load engine"     "$LOAD_ENGINE_USED"
    if [ -n "$BURN_SUMMARY" ]; then
        _br=$(printf '%s' "$BURN_SUMMARY" | awk '{ for(i=1;i<=NF;i++) if($i~/^rounds=/){sub(/^rounds=/,"",$i); print $i} }')
        _bg=$(printf '%s' "$BURN_SUMMARY" | awk '{ for(i=1;i<=NF;i++) if($i~/^moved_gb=/){sub(/^moved_gb=/,"",$i); print $i} }')
        _bs=$(printf '%s' "$BURN_SUMMARY" | awk '{ for(i=1;i<=NF;i++) if($i~/^gbps=/){sub(/^gbps=/,"",$i); print $i} }')
        t_row "Data verified under load" "${_bg} GB across ${_br} full-RAM round(s)  (avg ${_bs} GB/s)"
        t_row "Live burn errors" "$([ "$BURN_ERR" = "0" ] && printf '%s0%s' "$CG" "$CR" || printf '%s%s%s' "$CE" "$BURN_ERR" "$CR")"
    fi
    if [ -s "$DIMM_LOG" ]; then
        _dpk=$(stats_calc "$DIMM_LOG" 1000 1 | awk '{print $2}')
        t_row "DIMM temp (idle -> peak)" "$(dv "$idle_dimm") C -> ${_dpk} C"
        t_row "DIMM heat soak" "$dimm_soak"
    fi
    if [ -s "$TEMP_LOG" ]; then
        _cpk=$(stats_calc "$TEMP_LOG" 1000 1 | awk '{print $2}')
        t_row "CPU/IMC temp (idle -> peak)" "$(dv "$idle_temp") C -> ${_cpk} C"
        t_row "CPU/IMC heat soak" "$cpu_soak"
    fi
    [ -s "$RAM_LOG" ] && t_row "RAM pressure (idle -> peak)" "$(dv "$idle_ram")% -> $(stats_calc "$RAM_LOG" 1 0 | awk '{print $2}')%"
    [ -s "$PWR_LOG" ] && t_row "Package power (idle -> avg)" "$(dv "$idle_pwr") W -> $(stats_calc "$PWR_LOG" 1000 1 | awk '{print $3}') W"
    t_row "CPU throttle events" "$THR_DELTA"
    t_end

    if [ -s "$DIMM_LOG" ]; then
        hdr "DIMM TEMPERATURE TIMELINE"
        _dmin=$(stats_calc "$DIMM_LOG" 1000 1 | awk '{print $1}')
        _dmax=$(stats_calc "$DIMM_LOG" 1000 1 | awk '{print $2}')
        printf '  %s%s%s\n' "$CC" "$(sparkline "$DIMM_LOG" $((OS_COLS - 12)))" "$CR"
        printf '  %s%s C (low) .. %s C (high), left = start of load%s\n\n' "$CD" "$_dmin" "$_dmax" "$CR"
    fi
    if [ -s "$TEMP_LOG" ]; then
        hdr "CPU / IMC TEMPERATURE TIMELINE"
        _tmin=$(stats_calc "$TEMP_LOG" 1000 1 | awk '{print $1}')
        _tmax=$(stats_calc "$TEMP_LOG" 1000 1 | awk '{print $2}')
        printf '  %s%s%s\n' "$CC" "$(sparkline "$TEMP_LOG" $((OS_COLS - 12)))" "$CR"
        printf '  %s%s C (low) .. %s C (high), left = start of load%s\n\n' "$CD" "$_tmin" "$_tmax" "$CR"
    fi

    # ---- 5c. hot post-load verification ----
    if [ "$ACTIVE_ENGINE" = "c" ] && [ -x "$MEM_BIN" ]; then
        hdr "6. HOT POST-LOAD VERIFICATION"
        step "re-verifying ${TEST_MIB} MiB immediately while DIMMs & IMC are hot"
        "$MEM_BIN" --test "$TEST_MIB" "$THREADS" 1 1 --quick > "$OS_TMP/hot.out" 2>"$OS_TMP/hot.err" || true
        HOT_ERR=$(awk '/^TOTAL_ERR /{print $2; exit}' "$OS_TMP/hot.out")
        [ -z "$HOT_ERR" ] && HOT_ERR='?'

        if grep -q '^PASS ' "$OS_TMP/hot.out"; then
            t_head "HOT VERIFICATION RESULTS (${TEST_MIB} MiB)" "TEST PASS" "ERRORS" "TIME" "THROUGHPUT" "STATUS"
            awk '/^PASS /{ printf "%s\t%s\t%s\t%s\n", $2, $3, $4, $5 }' "$OS_TMP/hot.out" | \
            while IFS="$TAB" read -r _pn _pe _pt _pg; do
                _ps=$([ "$_pe" = "0" ] && printf '%sPASS%s' "$CG" "$CR" || printf '%sFAIL (%s)%s' "$CE" "$_pe" "$CR")
                t_row "$_pn" "$_pe" "${_pt}s" "${_pg} GB/s" "$_ps"
            done
            t_end
        fi
        if grep -q '^ERR ' "$OS_TMP/hot.out"; then
            t_head "FIRST BIT ERRORS DETECTED (HOT)" "PASS" "BYTE OFFSET" "EXPECTED" "ACTUAL" "XOR (BAD BITS)"
            awk '/^ERR /{ printf "%s\t%s\t%s\t%s\t%s\n", $2, $3, $4, $5, $6 }' "$OS_TMP/hot.out" | \
            while IFS="$TAB" read -r _ep _eo _ew _eg _ex; do
                t_row "$_ep" "$_eo" "$_ew" "$_eg" "${CE}$_ex${CR}"
            done
            t_end
        fi
    fi
fi

# ======================================================================
#  7. POST-TEST HARDWARE ERROR DELTA & FINAL VERDICT
# ======================================================================
hdr "VERDICT"

# shellcheck disable=SC2046
set -- $(edac_totals)
EDAC_CE_AFTER="$2"; EDAC_UE_AFTER="$3"
EDAC_CE_DELTA=$((EDAC_CE_AFTER - EDAC_CE_BEFORE))
EDAC_UE_DELTA=$((EDAC_UE_AFTER - EDAC_UE_BEFORE))

klog_mem_errors "$OS_TMP/klog_after"
KLOG_AFTER=$(wc -l < "$OS_TMP/klog_after" | tr -d ' ')
KLOG_NEW=$((KLOG_AFTER - KLOG_BEFORE))
[ "$KLOG_NEW" -lt 0 ] && KLOG_NEW=0

t_open "ASSESSMENT"

# --- Cold & Hot Pattern Test ---
if [ -z "$COLD_ERR" ]; then
    t_row "RAM pattern test" "${CY}not run - install gcc or memtester to test memory integrity${CR}"
elif [ "$COLD_ERR" = "0" ] && { [ -z "$HOT_ERR" ] || [ "$HOT_ERR" = "0" ]; } && \
     { [ -z "$BURN_ERR" ] || [ "$BURN_ERR" = "0" ]; }; then
    _extra=''
    [ "$MEM_LOAD" = "1" ] && [ "$HOT_ERR" = "0" ] && _extra=" (cold + sustained load + hot re-verify)"
    [ "$MEM_LOAD" = "1" ] && [ -z "$HOT_ERR" ] && _extra=" (cold + sustained load)"
    t_row "RAM integrity" "${CG}PASS - 0 bit errors across ${COLD_TESTED_MIB} MiB (${COLD_PASS_COUNT} passes)${_extra}${CR}"
elif [ "$COLD_ERR" = "0" ]; then
    t_row "RAM integrity" "${CE}FAIL - passed cold but failed under load/heat (burn: ${BURN_ERR:-0}, hot: ${HOT_ERR:-0}) - marginal RAM or unstable XMP/EXPO${CR}"
else
    t_row "RAM integrity" "${CE}FAIL - ${COLD_ERR} error(s) cold, ${BURN_ERR:-0} during load, ${HOT_ERR:-0} hot - faulty DIMM or unstable timings/voltage${CR}"
fi

# --- Hardware ECC / EDAC ---
if [ "$EDAC_MC" -gt 0 ]; then
    if [ "$EDAC_UE_DELTA" -gt 0 ] || [ "$EDAC_UE_AFTER" -gt 0 ]; then
        t_row "Hardware ECC (EDAC)" "${CE}${EDAC_UE_DELTA} new uncorrected ECC error(s) (${EDAC_UE_AFTER} total) - failing DIMM${CR}"
    elif [ "$EDAC_CE_DELTA" -gt 0 ]; then
        t_row "Hardware ECC (EDAC)" "${CY}${EDAC_CE_DELTA} new corrected ECC error(s) during test - marginal DIMM (ECC masked faults)${CR}"
    else
        t_row "Hardware ECC (EDAC)" "${CG}0 new CE / 0 UE errors across ${EDAC_MC} controller(s)${CR}"
    fi
else
    t_row "Hardware ECC (EDAC)" "${CD}no hardware ECC / EDAC - integrity relies on the pattern & load tests above${CR}"
fi

# --- Kernel MCE / OOM ---
if [ "$KLOG_NEW" -gt 0 ]; then
    t_row "Kernel stability" "${CE}${KLOG_NEW} new MCE / hardware memory / OOM event(s) logged during the run${CR}"
elif [ "$KLOG_BEFORE" -gt 0 ]; then
    t_row "Kernel stability" "${CY}clean during this run, but ${KLOG_BEFORE} older MCE/memory event(s) exist in dmesg${CR}"
else
    t_row "Kernel stability" "${CG}no MCE, hardware memory, or OOM events in kernel log${CR}"
fi

# --- XMP / EXPO & Configuration ---
if [ "$MAX_OC_MTS" -gt 0 ] && [ "$DMI_CFG_MTS" -gt 0 ]; then
    if [ $((DMI_CFG_MTS + 100)) -lt "$MAX_OC_MTS" ]; then
        t_row "XMP / EXPO profile" "${CY}running at ${DMI_CFG_MTS} MT/s (JEDEC base), while ${MAX_OC_LABEL} is available in BIOS${CR}"
    else
        t_row "XMP / EXPO profile" "${CG}running at ${DMI_CFG_MTS} MT/s (matches ${MAX_OC_LABEL})${CR}"
    fi
elif [ "$DMI_RATED_MTS" -gt 0 ] && [ "$DMI_CFG_MTS" -gt 0 ] && [ "$DMI_CFG_MTS" -lt "$DMI_RATED_MTS" ]; then
    t_row "Speed config" "${CY}configured at ${DMI_CFG_MTS} MT/s, below module rated ${DMI_RATED_MTS} MT/s - check BIOS XMP/EXPO${CR}"
elif [ "$DMI_CFG_MTS" -gt 0 ]; then
    t_row "Speed config" "${CG}running at ${DMI_CFG_MTS} MT/s${CR}"
fi

_mix=''
[ "$MIXED_BRAND" = "1" ] && _mix="$_mix brands"
[ "$MIXED_SIZE"  = "1" ] && _mix="$_mix capacities"
[ "$MIXED_RANK"  = "1" ] && _mix="$_mix ranks"
[ "$MIXED_SPEED" = "1" ] && _mix="$_mix speeds"
if [ -n "$_mix" ]; then
    t_row "Kit consistency" "${CY}mixed DIMM configuration detected:${_mix} - check dual-channel symmetry${CR}"
elif [ "$DIMM_USED" -ge 2 ]; then
    t_row "Kit consistency" "${CG}${DIMM_USED} matched DIMMs installed${CR}"
elif [ "$DIMM_USED" = "1" ]; then
    t_row "Kit consistency" "${CY}single DIMM installed (single-channel mode - adding a matching stick boosts bandwidth)${CR}"
fi

# --- Thermals ---
if [ -s "$DIMM_LOG" ]; then
    _dpeak=$(stats_calc "$DIMM_LOG" 1000 0 | awk '{print $2}')
    if [ "$_dpeak" -ge 65 ] 2>/dev/null; then
        t_row "DIMM thermals" "${CE}peak ${_dpeak} C - hot for DDR4/DDR5 (tREFI refresh instability likely above 55-65 C)${CR}"
    elif [ "$_dpeak" -ge 55 ] 2>/dev/null; then
        t_row "DIMM thermals" "${CY}peak ${_dpeak} C - warm under load, ensure case airflow over RAM${CR}"
    else
        t_row "DIMM thermals" "${CG}peak ${_dpeak} C - healthy${CR}"
    fi
fi
if [ -s "$TEMP_LOG" ]; then
    _cpeak=$(stats_calc "$TEMP_LOG" 1000 0 | awk '{print $2}')
    if [ "$_cpeak" -ge 95 ] 2>/dev/null; then
        t_row "CPU / IMC thermals" "${CE}peak ${_cpeak} C (throttle events: ${THR_DELTA})${CR}"
    elif [ "$_cpeak" -ge 85 ] 2>/dev/null; then
        t_row "CPU / IMC thermals" "${CY}peak ${_cpeak} C - warm (throttle events: ${THR_DELTA})${CR}"
    else
        t_row "CPU / IMC thermals" "${CG}peak ${_cpeak} C - healthy (throttle events: ${THR_DELTA})${CR}"
    fi
fi
t_end

note "deeper soak:   curl -fsSL $(os_url /memory.sh) | sudo DURATION=600 PASSES=3 FADE=15 sh"
note "note: userspace tests cannot touch kernel-reserved RAM - for 100% coverage boot Memtest86+ from USB"

os_footer
