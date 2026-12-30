#!/usr/bin/env bash
#
# rescue-copy.sh - copy a file from failing media, skipping unreadable records.
#
# Usage: rescue-copy.sh SOURCE_FILE TARGET_FOLDER [RECORD_SIZE]
#
# RECORD_SIZE defaults to 2048 bytes, the sector size of data CDs and DVDs.
#
# A zero-filled file of the same size is created first, then dd tries to copy
# everything. When dd hits an I/O error at record K, K is marked bad, the rest
# of the range is split in two, and the largest range still outstanding is
# tried next. Every readable record ends up at its correct offset; unreadable
# ones stay zero and are listed in TARGET.bad.
#
# Exit status: 0   everything copied
#              1   fatal error (bad arguments, target disk full, ...)
#              2   finished, but some records were unreadable
#              130 interrupted

set -u
export LC_ALL=C     # dd's messages are parsed below, so keep them in English

die() { echo "ERROR: $*" >&2; exit 1; }

[[ $# -eq 2 || $# -eq 3 ]] || die "usage: ${0##*/} SOURCE_FILE TARGET_FOLDER [RECORD_SIZE]"
src=$1
dir=$2
bs=${3:-2048}

[[ -f $src ]] || die "source is not a regular file: $src"
[[ $bs =~ ^[1-9][0-9]*$ ]] || die "record size must be a positive number of bytes"
mkdir -p -- "$dir" || die "cannot create target folder: $dir"

dst=${dir%/}/${src##*/}
badlog=$dst.bad
[[ ! -e $dst ]] || die "target already exists, not overwriting: $dst"

size=$(stat -L -c %s -- "$src") || die "cannot stat $src"
total=$(( (size + bs - 1) / bs ))       # the last record may be a short one

errfile=$(mktemp) || die "cannot create a temporary file"
trap 'rm -f -- "$errfile"' EXIT

# --- Create the blank target -------------------------------------------------
# fallocate reserves the space up front; truncate is the fallback for
# filesystems without support for it. Both give a file that reads as zeroes.
: > "$dst" || die "cannot create $dst"
if (( size > 0 )); then
    fallocate -l "$size" -- "$dst" 2>/dev/null ||
        truncate -s "$size" -- "$dst" || die "cannot allocate $size bytes for $dst"
fi

# --- State -------------------------------------------------------------------
pend_s=() pend_e=()     # outstanding ranges, first and last record inclusive
bad=()                  # records that could not be read
cur_s=0 cur_e=-1        # range being copied right now
attempts=0

add_range() {
    if (( $1 <= $2 )); then pend_s+=("$1"); pend_e+=("$2"); fi
}

# Move the largest outstanding range into cur_s/cur_e.
take_largest() {
    local i best=-1 len=0
    for i in "${!pend_s[@]}"; do
        if (( pend_e[i] - pend_s[i] + 1 > len )); then
            len=$(( pend_e[i] - pend_s[i] + 1 ))
            best=$i
        fi
    done
    cur_s=${pend_s[best]}
    cur_e=${pend_e[best]}
    unset "pend_s[best]" "pend_e[best]"
}

# copy_range FIRST LAST: sets $copied to the number of records written.
# Returns 0 if the whole range was copied, 1 if a record was unreadable.
copy_range() {
    local first=$1 count=$(( $2 - $1 + 1 )) rc
    local cmd=(dd if="$src" of="$dst" bs="$bs" skip="$first" seek="$first"
               count="$count" iflag=fullblock conv=notrunc)

    if (( count * bs >= 16777216 )); then       # show progress on long copies
        "${cmd[@]}" status=progress 2>&1 | tee "$errfile" >&2
        rc=${PIPESTATUS[0]}
    else
        "${cmd[@]}" 2> "$errfile"
        rc=$?
    fi

    # "12+1 records out" means 12 full records and 1 short one. With fullblock,
    # a short record can only be the last one in the file.
    copied=$(sed -n 's/^\([0-9]*\)+\([0-9]*\) records out.*/\1 \2/p' "$errfile" |
             tail -n 1 | { read -r full part && echo $(( full + part )); })

    if (( rc == 0 )); then
        [[ $copied == "$count" ]] ||
            die "dd copied ${copied:-?} of $count records without reporting an error"
        return 0
    fi

    # Only a read error may be skipped. Anything else (target disk full, disc
    # ejected) would otherwise be mistaken for bad records.
    if ! grep -q 'error reading .*Input/output error' "$errfile" ||
       [[ -z $copied ]] || (( copied >= count )); then
        cat -- "$errfile" >&2
        die "dd failed for a reason other than an unreadable record"
    fi
    return 1
}

# Read "first last" lines, merge neighbours, print them with byte offsets.
print_ranges() {
    sort -n | awk -v bs="$bs" '
        function out() { printf "%.0f-%.0f\t(starts at byte %.0f)\n", s, e, s * bs }
        NR == 1     { s = $1; e = $2; next }
        $1 == e + 1 { e = $2; next }
                    { out(); s = $1; e = $2 }
        END         { if (NR) out() }'
}

write_log() {
    local r i
    {
        echo "# source: $src"
        echo "# record size: $bs bytes, records: $total (numbered from 0)"
        echo "# unreadable records (zero-filled in the copy):"
        for r in "${bad[@]}"; do echo "$r $r"; done | print_ranges
        if (( cur_s <= cur_e || ${#pend_s[@]} > 0 )); then
            echo "# not completed because the run was interrupted:"
            {
                if (( cur_s <= cur_e )); then echo "$cur_s $cur_e"; fi
                for i in "${!pend_s[@]}"; do echo "${pend_s[i]} ${pend_e[i]}"; done
            } | print_ranges
        fi
    } > "$badlog"
}

on_interrupt() {
    trap '' INT TERM
    write_log
    echo >&2
    echo "INTERRUPTED: the copy is incomplete. See $badlog" >&2
    exit 130
}
trap on_interrupt INT TERM

# --- Main loop ---------------------------------------------------------------
echo "Copying $src -> $dst"
echo "$size bytes, $total records of $bs bytes"

add_range 0 $(( total - 1 ))

while (( ${#pend_s[@]} > 0 )); do
    take_largest
    attempts=$(( attempts + 1 ))
    echo "[$attempts] records $cur_s-$cur_e ..."

    if copy_range "$cur_s" "$cur_e"; then
        echo "    OK"
    else
        k=$(( cur_s + copied ))
        bad+=("$k")
        echo "    copied $copied, record $k is unreadable (${#bad[@]} bad so far)"

        # Split at the middle of the range just tried. If the error was at or
        # past the middle, split what is left after it instead.
        mid=$(( cur_s + (cur_e - cur_s + 1) / 2 ))
        if (( mid <= k + 1 )); then
            mid=$(( k + 1 + (cur_e - k) / 2 ))
        fi
        add_range $(( k + 1 )) $(( mid - 1 ))
        add_range "$mid" "$cur_e"
    fi
    cur_s=0 cur_e=-1
done

touch -r "$src" -- "$dst" 2>/dev/null       # keep the original timestamp

if (( ${#bad[@]} == 0 )); then
    echo "SUCCESS: all $total records copied to $dst"
    exit 0
fi

write_log
echo "PARTIAL: $(( total - ${#bad[@]} )) of $total records copied, ${#bad[@]} unreadable (left as zeroes)"
echo "Unreadable records are listed in $badlog:"
grep -v '^#' "$badlog" | head -n 20
if (( $(grep -vc '^#' "$badlog") > 20 )); then echo "..."; fi
exit 2
