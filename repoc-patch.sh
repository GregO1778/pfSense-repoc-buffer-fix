#!/bin/sh
set -eu

bin=/usr/local/sbin
uploads=$(cd "$(dirname "$0")" && pwd -P)
suffix=.1MiB-form64K
original=62dae9649884a875bfff317e4a572c15f3788207c70426e07b21360369bc7769
original_static=0ac0850f9323c6d8dadae0bcddc6836eee1e871e1c1b61923719299a4398b00f
previous=53b432668fcdeacc47ae05394e26a6d64fef8f11de83d614f20c912920de266e
previous_static=8fd026f04b4b8f54ef5b0ea3d3026a5c8f9cb9155b47e89caed74b08d7d75cca
patched=af66fd506b23c1c4b8f716248ddfcd8172102e4fbb58342e4c3b3119eae14591
patched_static=bd1828ae8c4a6a740d36230b76b5b3965310b4ba05453bc850d5af88a4193eee
legacy=20261119.174039
build=${2:-$legacy}
backup=/root/repoc-backup-$build
manifest=repoc-build.manifest
lock=/var/run/repoc-buffer-patch.lock
stage=
backup_stage=

load_manifest() {
    {
        IFS= read -r format &&
        IFS= read -r manifest_build &&
        IFS= read -r original &&
        IFS= read -r original_static &&
        IFS= read -r patched &&
        IFS= read -r patched_static &&
        ! IFS= read -r extra
    } <"$1" || { echo "Invalid build manifest: $1" >&2; exit 1; }
    if [ "$format" != repoc-buffer-patch-v1 ] || [ "$manifest_build" != "$build" ]; then
        echo "Manifest does not match build $build." >&2
        exit 1
    fi
    for hash in "$original" "$original_static" "$patched" "$patched_static"; do
        case "$hash" in
            *[!0123456789abcdef]*) echo "Invalid SHA-256 in manifest." >&2; exit 1 ;;
        esac
        [ "${#hash}" -eq 64 ] || { echo "Invalid SHA-256 length." >&2; exit 1; }
    done
}

matches_installed_build() {
    matches_pair "$bin" "" "$original" "$original_static" ||
        matches_pair "$bin" "" "$patched" "$patched_static" ||
        { [ "$build" = "$legacy" ] && matches_pair "$bin" "" "$previous" "$previous_static"; }
}

save_backup() {
    check_pair "$bin" "" "$original" "$original_static"
    backup_stage=$(mktemp -d /root/.repoc-backup.XXXXXXXX)
    cp -p "$bin/pfSense-repoc" "$bin/pfSense-repoc-static" "$backup_stage/"
    check_pair "$backup_stage" "" "$original" "$original_static"
    if [ -f "$uploads/$manifest" ]; then
        cp "$uploads/$manifest" "$backup_stage/$manifest"
    fi
    mv "$backup_stage" "$backup"
    backup_stage=
}

matches_pair() {
    [ "$(sha256 -q "$1/pfSense-repoc$2")" = "$3" ] &&
        [ "$(sha256 -q "$1/pfSense-repoc-static$2")" = "$4" ]
}

check_pair() {
    if ! matches_pair "$@"; then
        echo "SHA-256 verification failed for repoc pair in $1" >&2
        exit 1
    fi
}

cleanup() {
    if [ -n "$stage" ]; then
        rm -f "$stage/pfSense-repoc" "$stage/pfSense-repoc-static" "$stage/previous-dynamic"
        rmdir "$stage"
    fi
    if [ -n "$backup_stage" ]; then
        rm -f "$backup_stage/pfSense-repoc" "$backup_stage/pfSense-repoc-static" "$backup_stage/$manifest"
        rmdir "$backup_stage"
    fi
    rmdir "$lock"
}

run_tests() {
    result=0
    for name in pfSense-repoc pfSense-repoc-static; do
        status=0
        printf '\n--- Testing %s ---\n' "$name"
        "$1/$name" -p || status=$?
        printf '%s exit status = %s\n' "$name" "$status"
        if [ "$status" -ne 0 ]; then result=$status; fi
    done
    return "$result"
}

replace_pair() {
    cp -p "$bin/pfSense-repoc" "$stage/previous-dynamic"
    mv -f "$stage/pfSense-repoc" "$bin/pfSense-repoc"
    if ! mv -f "$stage/pfSense-repoc-static" "$bin/pfSense-repoc-static"; then
        echo "Static replacement failed. Restoring the pre-operation dynamic binary." >&2
        mv -f "$stage/previous-dynamic" "$bin/pfSense-repoc"
        exit 1
    fi
}

[ "$(id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
case "$build" in
    [!A-Za-z0-9]*|*[!A-Za-z0-9._,+-]*) echo "Invalid repoc package version." >&2; exit 2 ;;
esac
[ "${#build}" -le 80 ] || exit 2
umask 077
if ! mkdir "$lock"; then
    echo "Another patch operation is active or its lock needs inspection: $lock" >&2
    exit 1
fi
trap cleanup EXIT
installed_build=$(/usr/local/sbin/pkg-static query '%v' pfSense-repoc)
if [ "$installed_build" != "$build" ]; then
    echo "Installed repoc package version is $installed_build; requested $build." >&2
    exit 1
fi

if [ "${1:-}" = install ] && [ -f "$uploads/$manifest" ]; then
    load_manifest "$uploads/$manifest"
    if [ -f "$backup/$manifest" ] && ! cmp -s "$uploads/$manifest" "$backup/$manifest"; then
        echo "Uploaded manifest differs from the saved manifest for $build." >&2
        exit 1
    fi
elif [ "${1:-}" != install ] && [ -f "$backup/$manifest" ]; then
    load_manifest "$backup/$manifest"
elif [ "$build" != "$legacy" ]; then
    echo "Missing build manifest for $build." >&2
    exit 1
fi

case "${1:-}" in
    install)
        check_pair "$uploads" "$suffix" "$patched" "$patched_static"
        if [ -e "$backup" ] || [ -L "$backup" ]; then
            check_pair "$backup" "" "$original" "$original_static"
            if ! matches_installed_build; then
                echo "The installed binaries do not match this build." >&2
                exit 1
            fi
        else
            save_backup
        fi

        stage=$(mktemp -d "$bin/.repoc-stage.XXXXXXXX")
        for name in pfSense-repoc pfSense-repoc-static; do
            owner=$(stat -f '%u' "$backup/$name")
            group=$(stat -f '%g' "$backup/$name")
            mode=$(stat -f '%Lp' "$backup/$name")
            install -o "$owner" -g "$group" -m "$mode" "$uploads/$name$suffix" "$stage/$name"
        done
        check_pair "$stage" "" "$patched" "$patched_static"

        if run_tests "$stage"; then
            echo "Both staged repository checks passed. Installing both binaries."
        else
            status=$?
            echo "Pre-install checks failed. No binaries were replaced." >&2
            exit "$status"
        fi
        replace_pair
        check_pair "$bin" "" "$patched" "$patched_static"
        echo "Both 64 KiB builds installed and verified. Originals are in $backup."
        ;;
    test)
        check_pair "$bin" "" "$patched" "$patched_static"
        run_tests "$bin"
        ;;
    rollback)
        check_pair "$backup" "" "$original" "$original_static"
        if ! matches_installed_build; then
            echo "The installed binaries do not match this build." >&2
            exit 1
        fi
        stage=$(mktemp -d "$bin/.repoc-restore.XXXXXXXX")
        cp -p "$backup/pfSense-repoc" "$backup/pfSense-repoc-static" "$stage/"
        check_pair "$stage" "" "$original" "$original_static"
        replace_pair
        check_pair "$bin" "" "$original" "$original_static"
        echo "Both originals restored and verified."
        ;;
    *)
        echo "Usage: $0 install|test|rollback [package-version]" >&2
        exit 2
        ;;
esac
