#!/bin/sh
# ---------------------------------------------------------------------------
# lmepisowifi — https://github.com/lmepisowifi/tmwipgn6401v
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# Licensed under the GNU AGPLv3 (see LICENSE). Modifying or rewriting this
# file — including by running it through an LLM — does not remove these
# obligations: keep this notice, mark your changes, and offer Corresponding
# Source to network users (AGPLv3 §5, §13). See PROVENANCE.md before
# presenting this as your own original work.
# ---------------------------------------------------------------------------
#
# datalib.sh - the shared library of data-based rates (spec DATA_RATES_SPEC.md 1.1, 3.3, 3.8, 3.9).
#
# Self-contained: it defines its own BB, paths and lock, so it can be sourced by lmehspt.sh, by CGIs, by
# notify.sh and by reboot_sched.sh alike (no coin_config.env needed for the path defaults). Sourcing it runs
# no code except defaulting variables and defining functions; sourcing it twice only redefines the same
# functions. It must NOT source ratevalidity.sh (ratevalidity.sh sources this file, spec 5.3 S5-5).
#
# Byte arithmetic is done in awk and printed with %.0f, never in shell $(( )) (spec 1.6 rule 1).
# Lock order is _lock, then DATA_LOCK, never the reverse (spec A-6, A-34).
#
# Not in this file yet (open on issue #19, spec does not settle them): data_pause_mac, data_pause_all,
# grant_data, voucher_parse_stream, _data_ip_to_cid.

# ---- paths and settings (every one overridable from the environment) ----
BB="${BB:-}"
DATA_FILE="${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}"
DATA_BACKUP_A="${DATA_BACKUP_A:-${DATA_FILE}_backup_a}"
DATA_BACKUP_B="${DATA_BACKUP_B:-${DATA_FILE}_backup_b}"
DATA_BACKUP_GEN="${DATA_BACKUP_GEN:-${DATA_FILE}_backup_gen}"
RVD_FROZEN_FILE="${RVD_FROZEN_FILE:-/lmepisowifi/hotspot_data/rate_validity_data.txt}"
RVD_BOOT_ID_FILE="${RVD_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"   # same name and default as ratevalidity.sh: both must stamp the same boot
DATA_EMPTY_MARK="${DATA_EMPTY_MARK:-/tmp/hotspot_data_empty_expected}"
DATA_METER_PID="${DATA_METER_PID:-/tmp/hotspot_data_meter.pid}"
DATA_BEAT="${DATA_BEAT:-/tmp/hotspot_data_beat}"
DATA_CONFLICTS="${DATA_CONFLICTS:-/tmp/data_conflicts.txt}"
DATA_LOCK="${DATA_LOCK:-/tmp/hotspot_data.lock}"
DATA_ACTIVE_FILE="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
DATA_AWK="${DATA_AWK:-/lmepisowifi/hotspot/data_meter.awk}"
DATA_WL="${DATA_WL:-/lmepisowifi/hotspot_data/whitelist.txt}"
DATA_HOLD="${DATA_HOLD:-/tmp/hotspot_data_hold}"
DATA_TMIN="${DATA_TMIN:-0.25}"; DATA_TMAX="${DATA_TMAX:-1}"

# ---- lock, own PID, rate, hold, one metering tick: the tested code of spec 3.3 ----
_data_self_pid() { local _dx; read -r _DATA_PID _dx < /proc/self/stat; }

data_unlock() {
    local _do=""; { read -r _do < "$DATA_LOCK/pid"; } 2>/dev/null
    [ "$_do" = "${_DATA_PID:-$$}" ] || return 0
    $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null
}
data_lock() {   # $1 = optional max 0.1 s polls: give up (return 1) instead of waiting; without it, a 30 s failsafe steals the lock
    local _di=0 _de=0 _dhp
    while ! $BB mkdir "$DATA_LOCK" 2>/dev/null; do
        [ -n "$1" ] && [ "$_di" -ge "$1" ] && return 1
        if [ $((_di % 10)) -eq 0 ] && [ "$_di" -gt 0 ]; then
            if [ "$_di" -ge 300 ]; then
                $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null
            else
                _dhp=""; { read -r _dhp < "$DATA_LOCK/pid"; } 2>/dev/null
                if [ -z "$_dhp" ]; then
                    if [ "$_de" = 1 ]; then $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null; _de=0; else _de=1; fi
                elif ! kill -0 "$_dhp" 2>/dev/null; then
                    $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null
                fi
            fi
        fi
        $BB sleep 0.1 2>/dev/null || $BB sleep 1
        _di=$((_di + 1))
    done
    { echo "${_DATA_PID:-$$}" > "$DATA_LOCK/pid"; } 2>/dev/null
    return 0
}

# D-38 (spec 3.3): every function below that reads or writes a data file takes DATA_LOCK itself UNLESS this process already holds it, and releases it only
# if it took it (a LOCAL flag per function, passed to _data_unlock_if; a global flag breaks under nesting). "Holds" is the test data_unlock uses: the pid
# file names ${_DATA_PID:-$$} (a background subshell must call _data_self_pid first). NOTE the spec names this helper _data_held too, which is already
# the hold-marker test below (3.3 "a planned rebuild is in progress"): the lock test is _data_lock_held here (reported on #19).
_data_lock_held() { local _lh=""; { read -r _lh < "$DATA_LOCK/pid"; } 2>/dev/null; [ -n "$_lh" ] && [ "$_lh" = "${_DATA_PID:-$$}" ]; }
_data_unlock_if() { [ "$1" = 1 ] && data_unlock; return 0; }

data_rate_bps() {   # "50mbit" -> 6250000 (bytes per second, one direction); unparsable -> 12500000 (100 mbit, polls faster)
    $BB awk -v r="$1" 'BEGIN { u = tolower(r); n = r + 0; m = 0
        if (u ~ /gbps$/) m = 8e9; else if (u ~ /mbps$/) m = 8e6; else if (u ~ /kbps$/) m = 8e3
        else if (u ~ /g(bit)?$/) m = 1e9; else if (u ~ /m(bit)?$/) m = 1e6; else if (u ~ /k(bit)?$/) m = 1e3
        if (n > 0 && m > 0) printf "%.0f", n * m / 8; else printf "12500000" }'
}

_data_held() {   # a planned rebuild is in progress; ignore a hold older than 30 s (the daemon died mid-rebuild)
    [ -f "$DATA_HOLD" ] || return 1
    local _dh="" _du _dx; { read -r _dh < "$DATA_HOLD"; } 2>/dev/null; read -r _du _dx < /proc/uptime
    [ -n "$_dh" ] && [ $(( ${_du%%.*} - _dh )) -lt 30 ] && return 0
    $BB rm -f "$DATA_HOLD" 2>/dev/null; return 1
}

# One pass. $1 = optional MAC (snapshot of that client only), $2 = "force" (ignore the hold marker; used by snapshots and rebases, which the
# daemon calls while it holds the marker itself), $3 = "" | ul | dl | all (re-base after a rebuild). Sets DATA_EVENTS and DATA_NEXT. Return 0 = ran, 1 = could not read counters.
data_tick() {
    local _dup _dx _dnow _dwl _tk=0
    [ -n "$DATA_IPT" ] || data_env_init                  # [issue #19, D] not in the spec excerpt: a CGI that never ran data_env_init must not run an empty command
    DATA_EVENTS=""; DATA_NEXT="$DATA_TMAX"
    [ -s "$DATA_ACTIVE_FILE" ] || return 0
    [ -z "$2" ] && _data_held && return 0
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    read -r _dup _dx < /proc/uptime; _dnow=${_dup%%.*}
    _dwl="$DATA_WL"; [ -f "$_dwl" ] || _dwl=/dev/null
    if ! $DATA_IPT > "$DATA_ACTIVE_FILE.ul" 2>/dev/null; then _data_unlock_if "$_tk"; return 1; fi
    $DATA_TC > "$DATA_ACTIVE_FILE.tc" 2>/dev/null
    if ! DATA_EVENTS=$($BB awk -v f_ul="$DATA_ACTIVE_FILE.ul" -v f_tc="$DATA_ACTIVE_FILE.tc" -v f_arp="$DATA_ARP" \
            -v f_wl="$_dwl" -v f_act="$DATA_ACTIVE_FILE" -v now="$_dnow" -v out="$DATA_ACTIVE_FILE.tmp" -v only="$1" -v rebase="$3" \
            -v br="$HOTSPOT_BR" -v pfx="$DATA_PFX" -v rate="$DATA_RATE_BPS" -v tmin="$DATA_TMIN" -v tmax="$DATA_TMAX" \
            -f "$DATA_AWK" "$DATA_ACTIVE_FILE.ul" "$DATA_ACTIVE_FILE.tc" "$DATA_ARP" "$_dwl" "$DATA_ACTIVE_FILE"); then
        $BB rm -f "$DATA_ACTIVE_FILE.tmp" 2>/dev/null; _data_unlock_if "$_tk"; return 1
    fi
    $BB mv "$DATA_ACTIVE_FILE.tmp" "$DATA_ACTIVE_FILE"
    _data_unlock_if "$_tk"
    DATA_NEXT=${DATA_EVENTS##*NEXT }            # NEXT is always the last line: split it off with parameter expansion (no fork)
    case "$DATA_EVENTS" in *NEXT\ *) DATA_EVENTS=${DATA_EVENTS%NEXT *} ;; esac
    return 0
}

data_snapshot_mac() { data_tick "$1" force; }      # exact balance of one client, before a pause / kick / switch / rekey
data_snapshot_all() { data_tick "" force; }        # exact balances of all clients, before a planned counter reset
data_rebase_all() { data_tick "" force "$1"; }    # $1 = ul | dl | all: which counters the rebuild destroyed

data_env_init() {   # derive the meter's inputs from the daemon's own variables; safe to call repeatedly
    DATA_IPT="iptables -t filter -L HOTSPOT_FWD -v -n -x"
    DATA_TC="tc -s class show dev ${HOTSPOT_BR:-br1} parent 2:"
    DATA_ARP=/proc/net/arp
    DATA_PFX=${PORTAL_IP%.*}                                  # same /24 prefix ip_to_cid compares against
    DATA_RATE_BPS=$(data_rate_bps "${GLOBAL_RATE:-50mbit}")
}
data_hold()    { local _dx _dy; read -r _dx _dy < /proc/uptime; echo "${_dx%%.*}" > "$DATA_HOLD"; }
data_release() { $BB rm -f "$DATA_HOLD" 2>/dev/null; }

# ---- guarded stage/commit of DATA_FILE: the pattern of _users_file_stage_excl / _users_file_commit (lmehspt.sh) ----
# Call these INSIDE _lock. The stage and commit halves are the "_nl" primitives of D-38: they take NO lock, the caller holds DATA_LOCK across
# stage, append and commit (data_import, grant_data); _data_file_replace_excl below is the self-locking one-call form. Same read-error guard: grep -v exits 0
# (lines kept), 1 (every line matched, also an empty file: normal when the last row is removed), 2+ (read error).
_data_file_stage_excl() {   # $1 = MAC: stage "${DATA_FILE}.tmp" with every line except the one starting "$1 ", WITHOUT committing
    local mac="$1" existed=0 rc=0
    [ -e "$DATA_FILE" ] && existed=1
    if [ "$existed" -eq 1 ]; then
        $BB grep -v "^${mac} " "$DATA_FILE" > "${DATA_FILE}.tmp" 2>/dev/null || rc=$?
    else
        : > "${DATA_FILE}.tmp" 2>/dev/null || rc=2
    fi
    if [ "$rc" -gt 1 ]; then
        $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null
        logger -t datalib "data_balances.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
        return 1
    fi
    return 0
}
_data_file_commit() {   # commit "${DATA_FILE}.tmp": one atomic mv, then sync (unless $1 = nosync), the empty-expected marker, chmod 600
    $BB mv "${DATA_FILE}.tmp" "$DATA_FILE" || return 1
    [ "$1" = nosync ] || sync
    if [ -s "$DATA_FILE" ]; then $BB rm -f "$DATA_EMPTY_MARK" 2>/dev/null; else : > "$DATA_EMPTY_MARK" 2>/dev/null; fi
    $BB chmod 600 "$DATA_FILE" 2>/dev/null
    return 0
}
_data_file_replace_excl() {   # $1 = MAC: pure removal of that MAC's row, stage and commit in one call; takes DATA_LOCK unless already held (D-38)
    local _tk=0 _rc=1
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    if _data_file_stage_excl "$1" && _data_file_commit; then _rc=0; fi
    _data_unlock_if "$_tk"
    return $_rc
}

# ---- two-generation backup, the scheme of _backup_rotate (lmehspt.sh): skipped when the source is empty ----
_data_backup_rotate() {   # $1=source $2=backup_a $3=backup_b $4=gen_marker
    local src="$1" a="$2" b="$3" genf="$4" gen target
    [ -s "$src" ] || return 0
    { read -r gen < "$genf"; } 2>/dev/null
    if [ "$gen" = "a" ]; then target="$b"; gen="b"; else target="$a"; gen="a"; fi
    $BB cp "$src" "${target}.tmp" 2>/dev/null \
        && $BB mv "${target}.tmp" "$target" 2>/dev/null \
        && printf '%s' "$gen" > "$genf" 2>/dev/null
}
backup_data_file() {   # takes DATA_LOCK unless already held (D-38, bounded by DATA_LOCK_POLLS): a busy lock skips this backup, the next flush that writes asks again
    local _tk=0 _rc
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    _data_backup_rotate "$DATA_FILE" "$DATA_BACKUP_A" "$DATA_BACKUP_B" "$DATA_BACKUP_GEN"; _rc=$?
    _data_unlock_if "$_tk"
    return $_rc
}

# ---- display: spec 4.1.3 (decimal units, always rounded down; the division is in awk) ----
_fmt_bytes() {   # bytes -> "0 MB" | "<1 KB" | "N KB" | "N MB" | "N.N GB" (a trailing .0 dropped)
    $BB awk -v n="${1:-0}" 'BEGIN { n += 0
        if (n <= 0) print "0 MB"
        else if (n < 1000) print "<1 KB"
        else if (n < 1000000) printf "%.0f KB\n", int(n / 1000)
        else if (n < 1000000000) printf "%.0f MB\n", int(n / 1000000)
        else { t = int(n / 100000000); w = int(t / 10); f = t - w * 10
               if (f == 0) printf "%.0f GB\n", w; else printf "%.0f.%.0f GB\n", w, f } }'
}

# ---- whitelist (spec 3.9 rule 4): mirrors is_whitelisted; the daemon's own variable is not available to CGIs ----
data_is_whitelisted() {   # $1 = MAC with or without colons
    [ -f "$DATA_WL" ] || return 1
    local raw
    raw=$(printf '%s' "$1" | $BB tr -d ':' | $BB tr 'A-F' 'a-f')
    [ -n "$raw" ] && $BB grep -qi "^${raw}$" "$DATA_WL"
}

# ---- flush: persist the live balances (spec 3.8, D-4) ----
# data_flush_all: callers hold _lock; this takes DATA_LOCK itself unless this process already holds it (D-38; "data_lock $DATA_LOCK_POLLS": set DATA_LOCK_POLLS to bound the wait,
# then a busy lock returns 1 and nothing is written). Sets DATA_FLUSH_WROTE=1 when DATA_FILE changed, so the 300 s caller can run
# backup_data_file only then. With no active row it does nothing and writes nothing to flash (A-12). One sync, after the files.
data_flush_all() {
    local _dup _dx _dnow _dboot="" _dwrote=0 _drc _tk=0
    DATA_FLUSH_WROTE=0
    [ -s "$DATA_ACTIVE_FILE" ] || return 0
    [ -f "$DATA_FILE" ] || return 0                     # no data file, so nothing a live row could be mirrored into (I-3 writes it first)
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    read -r _dup _dx < /proc/uptime; _dnow=${_dup%%.*}
    { read -r _dboot < "$RVD_BOOT_ID_FILE"; } 2>/dev/null
    case "$_dboot" in
        ????????-????-????-????-????????????) case "$_dboot" in *[!0-9a-f-]*) _dboot="" ;; esac ;;
        *) _dboot="" ;;
    esac
    [ -n "$_dboot" ] || logger -t datalib "boot_id unreadable or malformed: no shadow rows written (spec 1.4 rule 3)" 2>/dev/null
    # step 2a: DATA_FILE rows of live MACs get REMAIN from the active row (TOTAL and LASTMODE unchanged); REMAIN 0 deletes the row
    $BB awk -v f_act="$DATA_ACTIVE_FILE" '
        FILENAME == f_act { if ($1 != "") { ar[$1] = $5 + 0; act[$1] = 1 }; next }
        { if ($1 in act) {
              r = ar[$1]; if (r <= 0) next
              t = $3 + 0; if (t < r) t = r
              lm = ($4 == "data" || $4 == "time") ? $4 : "data"
              printf "%s %.0f %.0f %s\n", $1, r, t, lm
          } else print $0 }' "$DATA_ACTIVE_FILE" "$DATA_FILE" > "${DATA_FILE}.tmp" 2>/dev/null
    _drc=$?
    if [ "$_drc" -ne 0 ]; then
        $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null
        logger -t datalib "data_flush_all: awk failed (rc=$_drc) - kept existing data_balances.txt" 2>/dev/null
        _data_unlock_if "$_tk"; return 1
    fi
    if $BB cmp -s "${DATA_FILE}.tmp" "$DATA_FILE" 2>/dev/null; then
        $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null
    else
        _data_file_commit nosync && { _dwrote=1; DATA_FLUSH_WROTE=1; }
    fi
    # step 2b and 3: shadow rows "MAC EXP NOW DEADLINE BOOT" for every live expiring bucket; orphan rows (no DATA_FILE row) are dropped
    local _dold="$RVD_FROZEN_FILE"; [ -f "$_dold" ] || _dold=/dev/null
    $BB awk -v f_act="$DATA_ACTIVE_FILE" -v f_dat="$DATA_FILE" -v now="$_dnow" -v boot="$_dboot" '
        FILENAME == f_act { m = $1; if (m == "") next; handled[m] = 1
                            if (($6 + 0) > 0 && boot != "") sh[m] = sprintf("%s %.0f %s %.0f %s", m, $6, now, $7, boot)
                            next }
        FILENAME == f_dat { have[$1] = 1; next }
        { if (($1 in have) && !($1 in handled)) print $0 }
        END { for (m in sh) if (m in have) print sh[m] }' "$DATA_ACTIVE_FILE" "$DATA_FILE" "$_dold" > "${RVD_FROZEN_FILE}.tmp" 2>/dev/null
    _drc=$?
    if [ "$_drc" -ne 0 ]; then
        $BB rm -f "${RVD_FROZEN_FILE}.tmp" 2>/dev/null
        logger -t datalib "data_flush_all: awk failed on the data bucket file (rc=$_drc) - kept existing" 2>/dev/null
    elif [ ! -s "${RVD_FROZEN_FILE}.tmp" ] && [ ! -e "$RVD_FROZEN_FILE" ]; then
        $BB rm -f "${RVD_FROZEN_FILE}.tmp" 2>/dev/null                 # not created when unused (1.4 rule 5)
    elif $BB cmp -s "${RVD_FROZEN_FILE}.tmp" "$RVD_FROZEN_FILE" 2>/dev/null; then
        $BB rm -f "${RVD_FROZEN_FILE}.tmp" 2>/dev/null
    else
        $BB mv "${RVD_FROZEN_FILE}.tmp" "$RVD_FROZEN_FILE" && { $BB chmod 600 "$RVD_FROZEN_FILE" 2>/dev/null; _dwrote=1; }
    fi
    [ "$_dwrote" -eq 1 ] && sync
    _data_unlock_if "$_tk"
    return 0
}

# ---- stopping the meter, and the stop sequence of spec 3.7 ----
data_meter_stop() {   # kill the metering loop named by DATA_METER_PID; drop DATA_LOCK if the killed meter held it
    local _dmp="" _dlp=""
    { read -r _dmp < "$DATA_METER_PID"; } 2>/dev/null
    if [ -n "$_dmp" ]; then
        kill "$_dmp" 2>/dev/null
        { read -r _dlp < "$DATA_LOCK/pid"; } 2>/dev/null
        [ "$_dlp" = "$_dmp" ] && { $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null; }
    fi
    $BB rm -f "$DATA_METER_PID" 2>/dev/null
    return 0
}
# data_stop_prepare: hold, exact snapshot of every running client, flush, stop the meter. DATA_ACTIVE_FILE is KEPT (S3-10, D-34): the sessions
# resume with the hotspot. The lock waits are bounded (DATA_STOP_POLLS tenth-seconds, default 50 = 5 s) and then it carries on, so a stop is never
# blocked by a stuck holder. The hold marker is left in place: the caller removes it with data_release after its rebuild, and one older than 30 s is
# ignored anyway. Callers that can hold _lock should do so (spec 2.6, 3.5); this function does not take it.
data_stop_prepare() {
    local _dsave="$DATA_LOCK_POLLS"
    data_hold
    DATA_LOCK_POLLS="${DATA_STOP_POLLS:-50}"
    data_snapshot_all
    data_flush_all
    DATA_LOCK_POLLS="$_dsave"
    data_meter_stop
    return 0
}
