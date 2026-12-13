#!/usr/bin/env bash
set -euo pipefail

readonly REVISION=6f9479c3d55f847c1b3769f28ceb99227f9858cf
readonly UPSTREAM=https://gitlab.freedesktop.org/libfprint/libfprint.git

die() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./install.sh [--build-only]

Build libfprint and the Samsung 7301 matcher helper, then install them with sudo.
With --build-only, leave the artifacts in a private staging directory and print
its path. Set LIBFPRINT_SRC to a local libfprint git repository for offline use.
EOF
}

build_only=0
case $# in
  0) ;;
  1)
    case $1 in
      --build-only) build_only=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
    ;;
  *) usage >&2; exit 2 ;;
esac

[[ $EUID -ne 0 ]] || die 'run as a regular user; sudo is used only for installation'

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
for command in git tar meson ninja dotnet awk; do
  command -v "$command" >/dev/null 2>&1 || die "required command not found: $command"
done
if [[ $build_only -eq 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die 'required command not found: sudo'
fi
[[ -f "$script_dir/contrib/samsung7301.c" ]] || die 'contrib/samsung7301.c is missing'
[[ -f "$script_dir/contrib/sourceafis-matcher/SourceAfisMatcher.csproj" ]] || die 'the matcher project is missing'

umask 077
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/samsung7301-install.XXXXXXXX") || die 'could not create private build directory'
work_dir=$(cd -- "$work_dir" && pwd -P)
keep_work=0
cleanup() {
  if [[ $keep_work -eq 0 && -n ${work_dir:-} && -d $work_dir ]]; then
    rm -rf -- "$work_dir"
  fi
}
trap cleanup EXIT

source_dir="$work_dir/libfprint"
build_dir="$work_dir/build"
stage_dir="$work_dir/output"
matcher_dir="$work_dir/matcher"
mkdir -m 700 -- "$source_dir" "$stage_dir" "$matcher_dir"
cp -- "$script_dir"/contrib/sourceafis-matcher/{Program.cs,SourceAfisMatcher.csproj,NuGet.config} "$matcher_dir/"

if [[ -n ${LIBFPRINT_SRC:-} ]]; then
  git -C "$LIBFPRINT_SRC" cat-file -e "$REVISION^{commit}" 2>/dev/null ||
    die "LIBFPRINT_SRC does not contain pinned commit $REVISION"
  git -C "$LIBFPRINT_SRC" archive --format=tar "$REVISION" | tar -xf - -C "$source_dir" ||
    die 'could not archive the pinned libfprint source'
else
  git init --quiet "$source_dir"
  git -C "$source_dir" fetch --quiet --depth=1 "$UPSTREAM" "$REVISION"
  git -C "$source_dir" checkout --quiet --detach "$REVISION" || die "could not check out libfprint $REVISION"
fi

add_meson_entry() {
  local file=$1 anchor=$2 entry=$3
  awk -v anchor="$anchor" -v entry="$entry" '
    { print }
    $0 == anchor { print entry; found++ }
    END { if (found != 1) exit 1 }
  ' "$file" > "$file.tmp" || die "unexpected driver table in $file"
  mv -- "$file.tmp" "$file"
}

cp -- "$script_dir/contrib/samsung7301.c" "$source_dir/libfprint/drivers/samsung7301.c"
add_meson_entry \
  "$source_dir/libfprint/meson.build" \
  "    'fpcmoc' : files('drivers/fpcmoc/fpc.c')," \
  "    'samsung7301' : files('drivers/samsung7301.c'),"
add_meson_entry \
  "$source_dir/meson.build" \
  "    'fpcmoc': {}," \
  "    'samsung7301': {},"

printf 'Configuring pinned libfprint %s...\n' "$REVISION"
meson setup "$build_dir" "$source_dir" \
  --prefix=/usr/local --libdir=lib \
  -Ddoc=false -Dintrospection=false -Dinstalled-tests=false
printf 'Building libfprint...\n'
ninja -C "$build_dir" libfprint/libfprint-2.so.2.0.0
printf 'Publishing matcher helper...\n'
dotnet publish "$matcher_dir/SourceAfisMatcher.csproj" -c Release -r linux-x64 --output "$stage_dir"
cp -- "$build_dir/libfprint/libfprint-2.so.2.0.0" "$stage_dir/"
chmod 755 "$stage_dir/libfprint-2.so.2.0.0" "$stage_dir/libfprint-samsung7301-afis"

if [[ $build_only -eq 1 ]]; then
  rm -rf -- "$source_dir" "$build_dir" "$matcher_dir"
  keep_work=1
  printf 'Build artifacts staged at: %s\n' "$stage_dir"
  printf '  %s/libfprint-2.so.2.0.0\n' "$stage_dir"
  printf '  %s/libfprint-samsung7301-afis\n' "$stage_dir"
  exit 0
fi

sudo -- bash -s -- \
  "$stage_dir/libfprint-samsung7301-afis" \
  "$stage_dir/libfprint-2.so.2.0.0" <<'ROOT_INSTALL_SCRIPT'
set -euo pipefail

helper_source=$1
library_source=$2
helper_path=/usr/local/libexec/libfprint-samsung7301-afis
library_dir=/usr/local/lib
library_path=$library_dir/libfprint-2.so.2.0.0
soname_path=$library_dir/libfprint-2.so.2
linker_path=$library_dir/libfprint-2.so
backup_root=/var/backups/samsung7301-libfprint

[[ -f $helper_source && -x $helper_source ]] || { echo 'staged matcher helper is missing or not executable' >&2; exit 1; }
[[ -f $library_source ]] || { echo 'staged libfprint library is missing' >&2; exit 1; }

mkdir -p -m 755 "$library_dir" /usr/local/libexec
install -d -o root -g root -m 700 "$backup_root"
backup_dir=$(mktemp -d "$backup_root/backup.XXXXXXXX")

declare -A target=(
  [helper]="$helper_path"
  [library]="$library_path"
  [soname]="$soname_path"
  [linker]="$linker_path"
)
for name in helper library soname linker; do
  path=${target[$name]}
  if [[ -d $path && ! -L $path ]]; then
    echo "refusing to replace directory at $path" >&2
    exit 1
  fi
  if [[ -e $path || -L $path ]]; then
    cp -a -- "$path" "$backup_dir/$name"
  fi
done

transaction_active=1
temporary_paths=()
rollback() {
  local failed=0 name path temporary_dir
  set +e
  for name in helper library soname linker; do
    path=${target[$name]}
    if [[ -e $backup_dir/$name || -L $backup_dir/$name ]]; then
      temporary_dir=$(mktemp -d "$(dirname -- "$path")/.samsung7301-rollback.XXXXXXXX") || { failed=1; continue; }
      if cp -a -- "$backup_dir/$name" "$temporary_dir/item" && mv -fT -- "$temporary_dir/item" "$path"; then
        rmdir -- "$temporary_dir" || failed=1
      else
        rm -rf -- "$temporary_dir"
        failed=1
      fi
    else
      rm -f -- "$path" || failed=1
    fi
  done
  ldconfig || failed=1
  systemctl restart fprintd || failed=1
  return "$failed"
}
on_exit() {
  local status=$?
  local temporary
  trap - EXIT
  for temporary in "${temporary_paths[@]}"; do
    rm -f -- "$temporary" || true
  done
  if [[ $status -ne 0 && $transaction_active -eq 1 ]]; then
    echo "Installation failed; restoring prior files from $backup_dir" >&2
    if ! rollback; then
      echo "Rollback was incomplete; recovery files remain in $backup_dir" >&2
    fi
  fi
  exit "$status"
}
trap on_exit EXIT

atomic_install() {
  local source=$1 destination=$2 temporary
  temporary=$(mktemp "$(dirname -- "$destination")/.samsung7301-install.XXXXXXXX")
  temporary_paths+=("$temporary")
  install -o root -g root -m 755 -- "$source" "$temporary"
  mv -fT -- "$temporary" "$destination"
}
atomic_link() {
  local link_target=$1 destination=$2 temporary
  temporary=$(mktemp "$(dirname -- "$destination")/.samsung7301-link.XXXXXXXX")
  temporary_paths+=("$temporary")
  rm -f -- "$temporary"
  ln -s -- "$link_target" "$temporary"
  mv -fT -- "$temporary" "$destination"
}

systemctl stop fprintd
atomic_install "$helper_source" "$helper_path"
atomic_install "$library_source" "$library_path"
atomic_link libfprint-2.so.2.0.0 "$soname_path"
atomic_link libfprint-2.so.2 "$linker_path"
ldconfig
systemctl restart fprintd

loaded=0
for _ in {1..20}; do
  if systemctl is-active --quiet fprintd; then
    pid=$(systemctl show --property=MainPID --value fprintd 2>/dev/null || true)
    if [[ $pid =~ ^[1-9][0-9]*$ ]] &&
       [[ -r /proc/$pid/maps ]] &&
       awk -v path="$library_path" '$6 == path && NF == 6 { seen=1 } END { exit !seen }' "/proc/$pid/maps"; then
      loaded=1
      break
    fi
  fi
  sleep 1
done
[[ $loaded -eq 1 ]] || { echo "fprintd did not start with $library_path loaded" >&2; exit 1; }

transaction_active=0
echo "Installed helper and libfprint driver; previous files are backed up in $backup_dir"
ROOT_INSTALL_SCRIPT
