#!/bin/sh
# L20: command-line conventions: per-command help, --version, "--", a missing
# option value, and options that only go with config --add-missing.
# Needs no disk and no root; every command here fails or exits before it
# could touch a device.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dk="$root/zig-out/bin/dklilo"
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
run() { timeout 10 "$dk" "$@" </dev/null >"$d/out" 2>"$d/err" && rc=0 || rc=$?; }

# 1. Help for every command: stdout only, status 0, within 80 columns.
for c in check password install-bios install-uefi config mkiso-images efi-loader isohybrid; do
    for flag in --help -h; do
        run "$c" $flag
        [ $rc -eq 0 ] || fail "$c $flag: status $rc"
        [ ! -s "$d/err" ] || fail "$c $flag wrote to stderr"
        grep -q "^Usage: dklilo $c" "$d/out" || fail "$c $flag: no usage line"
        [ -z "$(awk 'length > 80' "$d/out")" ] || fail "$c $flag: line over 80 columns"
    done
    run help "$c"
    grep -q "^Usage: dklilo $c" "$d/out" && [ $rc -eq 0 ] || fail "help $c"
done
run help nosuch
[ $rc -eq 2 ] && grep -q "unknown command 'nosuch'" "$d/err" || fail "help nosuch"
echo "PASS: per-command help"

# 2. -h after a value option is that option's value, not a request for help.
run check --device -h "$d/none.conf"
[ $rc -eq 1 ] && ! grep -q '^Usage' "$d/out" || fail "-h as a value (status $rc)"
echo "PASS: -h as an option value"

# 3. --version.
for flag in --version -V; do
    run $flag
    [ $rc -eq 0 ] && grep -q '^dklilo [0-9]' "$d/out" && [ "$(wc -l < "$d/out")" -eq 1 ] || fail "$flag"
done
echo "PASS: --version"

# 4. "--" ends the options: a path may start with "-".
run check -- -nosuch.conf
[ $rc -eq 1 ] && grep -q 'nosuch.conf' "$d/err" && ! grep -q '^Usage' "$d/err" || fail "-- path (status $rc)"
run check -nosuch.conf
[ $rc -eq 2 ] || fail "without --, an unknown option is a usage error"
echo "PASS: --"

# 5. A missing option value is named.
run config --config
[ $rc -eq 2 ] && [ "$(cat "$d/err")" = "dklilo: option --config requires an argument" ] || fail "missing value"
run check --device
[ $rc -eq 2 ] && grep -q "option --device requires an argument" "$d/err" || fail "missing value, check"
echo "PASS: option requires an argument"

# 6. Options that belong to --add-missing, and the ones that do not.
for o in --dry-run --no-backup --yes; do
    run config $o
    [ $rc -eq 2 ] && grep -q "dklilo: config: $o only applies with --add-missing" "$d/err" || fail "$o without --add-missing"
done
run config --config x.conf
[ $rc -eq 2 ] && grep -q -- "--config only applies with --add-missing" "$d/err" || fail "--config"
run config --add-missing -o x
[ $rc -eq 2 ] && grep -q -- "-o and --force do not apply with --add-missing" "$d/err" || fail "-o with --add-missing"
echo "PASS: --add-missing options"
