#!/bin/sh
# Install a Flame cluster node and client tools from a release package: the head node, or a worker.
#
#   curl -fsSL https://xflops.io/flame/setup.sh | sh                              # the head node
#   curl -fsSL https://xflops.io/flame/setup.sh | sh -s -- --join                 # a worker
#
# See docs/designs/RFE683-script-install/FS.md. POSIX sh; run as root for the default prefix.
set -eu

FLAME_LIB_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/lib" || FLAME_LIB_DIR=/nonexistent
# Shared by build.sh, setup.sh and sdk.sh. POSIX sh. It is sourced from a checkout and inlined into the
# hosted setup.sh and sdk.sh by scripts/inline.sh, so it must not rely on its own location except to find
# the flmenv.sh.in template (the inlined copy carries the template instead).

FLAME_REPO="${FLAME_REPO:-xflops/flame}"
FLAME_PACKAGE_FORMAT=1
# Packaged scripts carry their release tag. Shared installers resolve the latest stable release.
FLAME_DEFAULT_VERSION=""

log() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
need() { have "$1" || die "$1 is required but was not found"; }

# detect_platform sets FLAME_OS and FLAME_ARCH (amd64 or arm64), as release assets are named.
# FLAME_OS and FLAME_ARCH override the detection, for tests and for fetching another platform.
detect_platform() {
    if [ -z "${FLAME_OS:-}" ]; then
        case "$(uname -s)" in
            Linux) FLAME_OS=linux ;;
            *) die "unsupported operating system $(uname -s): Flame releases are built for Linux" ;;
        esac
    fi
    if [ -z "${FLAME_ARCH:-}" ]; then
        case "$(uname -m)" in
            x86_64 | amd64) FLAME_ARCH=amd64 ;;
            aarch64 | arm64) FLAME_ARCH=arm64 ;;
            *) die "unsupported architecture $(uname -m)" ;;
        esac
    fi
}

# Compare the release line so v0.8.0-rc1 and all v0.8 patch releases qualify.
check_version() {
    case "$1" in
        latest) return 0 ;;
        v0.[0-7].* | *[!0-9v.rc-]*) ;;
        *)
            if printf '%s\n' "$1" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc[1-9][0-9]*)?$'; then
                return 0
            fi
            ;;
    esac
    die "unsupported Flame version '$1'. Set FLAME_VERSION to a v0.8 or newer release (e.g. v0.8.1 or v0.8.0-rc1) or latest"
}

# resolve_tag TAG: TAG when given, else $FLAME_VERSION, else the release this script was published
# with, else the latest release (the redirect of /releases/latest names the tag). Prints the tag.
resolve_tag() {
    tag="${1:-${FLAME_VERSION:-$FLAME_DEFAULT_VERSION}}"
    if [ -z "$tag" ]; then
        need curl
        url="${FLAME_LATEST_URL:-https://github.com/$FLAME_REPO/releases/latest}"
        final="$(curl -fsSL -o /dev/null -w '%{url_effective}' "$url")" \
            || die "could not find the latest release at $url"
        tag="${final##*/}"
        case "$tag" in
            "" | latest) die "could not find the latest release at $url" ;;
        esac
    fi
    check_version "$tag"
    printf '%s' "$tag"
}

# release_base TAG: where the release assets are, $FLAME_BASE_URL when set (a mirror, or a directory).
release_base() {
    printf '%s' "${FLAME_BASE_URL:-https://github.com/$FLAME_REPO/releases/download/$1}"
}

# download URL DEST: returns non-zero when the download fails (the caller decides what that means).
download() {
    need curl
    curl -fsSL --retry 3 -o "$2" "$1"
}

sha256_of() {
    if have sha256sum; then
        sha256sum "$1" | cut -d' ' -f1
    elif have shasum; then
        shasum -a 256 "$1" | cut -d' ' -f1
    elif have openssl; then
        openssl dgst -sha256 "$1" | sed 's/^.*= //'
    else
        die "sha256sum, shasum or openssl is required to verify downloads"
    fi
}

# verify_checksum FILE SUMFILE: the first field of SUMFILE (a sha256sum line) must be FILE's digest.
verify_checksum() {
    expected="$(cut -d' ' -f1 "$2" | tr 'A-F' 'a-f' | head -n 1)"
    [ -n "$expected" ] || die "the checksum file $2 is empty"
    actual="$(sha256_of "$1")"
    [ "$expected" = "$actual" ] || die "checksum mismatch for $1: expected $expected, got $actual"
}

# fetch_verified URL DEST: download URL and URL.sha256 (required), verify, and leave DEST.
fetch_verified() {
    download "$1" "$2" || die "failed to download $1"
    download "$1.sha256" "$2.sha256" 2>/dev/null \
        || die "$1 must be published with its .sha256 file, next to it"
    verify_checksum "$2" "$2.sha256"
    rm -f "$2.sha256"
}

# is_package DIR: DIR is an extracted release package.
is_package() { [ -f "$1/PACKAGE_FORMAT" ] && [ -d "$1/bin" ] && [ -d "$1/wheels" ]; }

# package_in DIR: DIR when it is a package, else its only subdirectory that is one.
package_in() {
    if is_package "$1"; then
        printf '%s' "$1"
        return 0
    fi
    found=""
    count=0
    for entry in "$1"/*; do
        [ -d "$entry" ] || continue
        count=$((count + 1))
        found="$entry"
    done
    if [ "$count" -eq 1 ] && is_package "$found"; then
        printf '%s' "$found"
        return 0
    fi
    return 1
}

# own_package: the package this script is running from (<package>/sbin/<script>), when it is. A script
# piped from a URL has no file of its own, so it never is.
own_package() {
    [ -f "$0" ] || return 1
    dir="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)" || return 1
    is_package "$dir" || return 1
    printf '%s' "$dir"
}

# check_package DIR: verify the package layout and release line.
check_package() {
    format="$(cat "$1/PACKAGE_FORMAT")"
    [ "$format" = "$FLAME_PACKAGE_FORMAT" ] \
        || die "the package has format $format, this script supports format $FLAME_PACKAGE_FORMAT; use a newer one"
    check_version "$(cat "$1/VERSION")"
}

# confirm QUESTION: ask on the terminal and return 0 for yes, 1 for no, 2 when there is no terminal. The
# answer comes from the terminal, not stdin, which is the script itself when it is piped from curl.
# FLAME_TTY names another file to read the answer from (tests).
confirm() {
    tty="${FLAME_TTY:-/dev/tty}"
    (: < "$tty") 2>/dev/null || return 2
    printf '%s [y/N]: ' "$1" >&2
    read -r answer < "$tty" || answer=""
    case "$answer" in y | Y | yes | YES) return 0 ;; esac
    return 1
}

# pep440 TAG: the Python version of a release tag (v0.7.0 is 0.7.0, v0.7.0-rc3 is 0.7.0rc3).
pep440() {
    printf '%s' "$1" | sed -e 's/^v//' -e 's/-rc\.\{0,1\}\([0-9]\)/rc\1/'
}

# flmenv_template: the path of flmenv.sh.in, from the checkout or, in a hosted script, a copy written
# from the template embedded by inline.sh.
flmenv_template() {
    if [ -n "${FLAME_FLMENV_TEMPLATE:-}" ] && [ -f "$FLAME_FLMENV_TEMPLATE" ]; then
        printf '%s' "$FLAME_FLMENV_TEMPLATE"
    elif [ -f "${FLAME_LIB_DIR:-/nonexistent}/../flmenv.sh.in" ]; then
        printf '%s' "$FLAME_LIB_DIR/../flmenv.sh.in"
    else
        embedded="$(mktemp)"
        cat > "$embedded" <<'FLAME_FLMENV_TEMPLATE'
#!/bin/bash
# Flame Environment Setup Script
# Generated from flmenv.sh.in by Flame's setup.sh or sdk.sh; @PREFIX@ and @PYTHON_VERSIONS@ are the
# placeholders they replace (with sed), so an image can render its own copy the same way.
#
# Usage:
#   source @PREFIX@/sbin/flmenv.sh [OPTIONS]
#
# Options:
#   --python-version VERSION  Python version to use (e.g., 3.11, 3.12)
#                             If not specified, uses the version of python3 on PATH when
#                             installed, otherwise the latest installed version
#
# Available Python versions: @PYTHON_VERSIONS@

# Flame installation prefix
export FLAME_HOME="@PREFIX@"

# Add Flame binaries to PATH
if [[ ":$PATH:" != *":@PREFIX@/bin:"* ]]; then
    export PATH="@PREFIX@/bin:$PATH"
fi

# UV and pip cache directories (shared across containers)
export UV_CACHE_DIR="$FLAME_HOME/data/cache/uv"
export PIP_CACHE_DIR="$FLAME_HOME/data/cache/pip"
export UV_LINK_MODE=copy

# Create cache directories if they don't exist
mkdir -p "$UV_CACHE_DIR" 2>/dev/null || true
mkdir -p "$PIP_CACHE_DIR" 2>/dev/null || true

# Parse arguments
FLAME_PYTHON_VERSION=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --python-version)
            FLAME_PYTHON_VERSION="$2"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

# Prefer the version of the python3 on PATH when flamepy is installed for it: native
# extensions such as grpc only load under the interpreter they were built for.
if [ -z "$FLAME_PYTHON_VERSION" ]; then
    FLAME_SYSTEM_PYTHON_VERSION=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)
    if [ -n "$FLAME_SYSTEM_PYTHON_VERSION" ] && [ -d "$FLAME_HOME/lib/python$FLAME_SYSTEM_PYTHON_VERSION/site-packages" ]; then
        FLAME_PYTHON_VERSION="$FLAME_SYSTEM_PYTHON_VERSION"
    fi
    unset FLAME_SYSTEM_PYTHON_VERSION
fi

# Otherwise use the latest installed Python version
if [ -z "$FLAME_PYTHON_VERSION" ]; then
    FLAME_PYTHON_VERSION=$(ls -1d "$FLAME_HOME"/lib/python*/site-packages 2>/dev/null \
        | sed 's|.*/python\([0-9.]*\)/site-packages|\1|' \
        | sort -V \
        | tail -1)
fi
export FLAME_PYTHON_VERSION

# Python environment for flamepy
FLAME_LD_DIRS=""
FLAME_MATCHED_SITE_PACKAGES=""
if [ -n "$FLAME_PYTHON_VERSION" ]; then
    FLAME_SITE_PACKAGES="@PREFIX@/lib/python$FLAME_PYTHON_VERSION/site-packages"
    if [ -d "$FLAME_SITE_PACKAGES" ]; then
        if [[ ":$PYTHONPATH:" != *":$FLAME_SITE_PACKAGES:"* ]]; then
            export PYTHONPATH="$FLAME_SITE_PACKAGES:$PYTHONPATH"
            FLAME_MATCHED_SITE_PACKAGES="$FLAME_SITE_PACKAGES"
        fi

        # Find all directories containing shared libraries for native extensions
        while IFS= read -r dir; do
            [ -z "$dir" ] && continue
            abs_dir=$(cd "$dir" 2>/dev/null && pwd)
            if [ -n "$abs_dir" ] && [[ ":$LD_LIBRARY_PATH:" != *":$abs_dir:"* ]]; then
                export LD_LIBRARY_PATH="$abs_dir:$LD_LIBRARY_PATH"
                FLAME_LD_DIRS="$FLAME_LD_DIRS $abs_dir"
            fi
        done < <(find "$FLAME_SITE_PACKAGES" \( -name "*.so" -o -name "*.dylib" \) -type f 2>/dev/null | xargs -r -n1 dirname 2>/dev/null | sort -u)
    fi
fi

# Print environment info (only when sourced interactively)
if [[ $- == *i* ]]; then
    echo "Flame environment loaded:"
    echo "  FLAME_HOME=$FLAME_HOME"
    echo "  PATH includes: @PREFIX@/bin"
    echo "  UV_CACHE_DIR=$UV_CACHE_DIR"
    echo "  PIP_CACHE_DIR=$PIP_CACHE_DIR"
    if [ -n "$FLAME_MATCHED_SITE_PACKAGES" ]; then
        echo "  PYTHONPATH includes: $FLAME_MATCHED_SITE_PACKAGES (Python $FLAME_PYTHON_VERSION)"
    elif [ -n "$FLAME_PYTHON_VERSION" ]; then
        echo "  Warning: No flamepy installation found for Python $FLAME_PYTHON_VERSION"
        echo "  Available versions: @PYTHON_VERSIONS@"
    fi
    if [ -n "$FLAME_LD_DIRS" ]; then
        echo "  LD_LIBRARY_PATH includes: $FLAME_LD_DIRS"
    fi
fi
FLAME_FLMENV_TEMPLATE
        printf '%s' "$embedded"
    fi
}

# render_flmenv TEMPLATE OUT PREFIX VERSIONS: write OUT from TEMPLATE with @PREFIX@ and
# @PYTHON_VERSIONS@ replaced; VERSIONS is a space-separated list, rendered as "3.11" "3.12".
render_flmenv() {
    quoted=""
    for version in $4; do
        quoted="$quoted\"$version\" "
    done
    quoted="${quoted% }"
    sed -e "s|@PREFIX@|$3|g" -e "s|@PYTHON_VERSIONS@|$quoted|g" "$1" > "$2"
    chmod 0755 "$2"
}

# python_version_of PYTHON: major.minor of the interpreter, empty when it does not run.
python_version_of() {
    "$1" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true
}

# newest_version LIST: the highest major.minor in a space-separated list.
newest_version() {
    # shellcheck disable=SC2086 # the list is space-separated on purpose
    printf '%s\n' $1 | sort -t. -k1,1n -k2,2n | tail -n 1
}

# load_dotenv FILE: export the FLAME_* settings of a .env file (KEY=VALUE lines, # comments, optional
# "export " and quotes) that the environment does not already set; the environment wins.
load_dotenv() {
    [ -f "$1" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*|*=*) ;; *) continue ;; esac
        case "$line" in ''|'#'*) continue ;; esac
        line="${line#export }"
        key="${line%%=*}"
        val="${line#*=}"
        case "$key" in FLAME_*) ;; *) continue ;; esac
        case "$key" in *[!A-Za-z0-9_]*) continue ;; esac
        case "$val" in
            \"*\") val="${val#\"}"; val="${val%\"}" ;;
            \'*\') val="${val#\'}"; val="${val%\'}" ;;
        esac
        eval "[ -z \"\${$key+x}\" ]" || continue
        export "$key=$val"
    done < "$1"
}

# check_settings NAME...: refuse a setting that cannot go into double-quoted YAML. It runs in the script's
# own shell, so die stops the script; setting runs in a subshell and cannot.
check_settings() {
    for name in "$@"; do
        eval "value=\"\${$name:-}\""
        case "$value" in
            *\"*|*"
"*) die "$name must not contain a double quote or a newline" ;;
        esac
    done
}

# setting NAME DEFAULT: the value of $NAME, else DEFAULT.
setting() {
    eval "value=\"\${$1:-}\""
    [ -n "$value" ] || value="$2"
    printf '%s' "$value"
}

usage() {
    cat <<'USAGE'
usage: setup.sh [--join] [--prefix DIR] [--package DIR|FILE|URL] [--version TAG]
                [--python-version V]... [--no-systemd] [--force]

  (no --join)          install the head node: the session manager
  --join               install a worker: the executor manager and the object cache
  --prefix DIR         installation directory (default /usr/local/flame)
  --package X          a package directory, a .tar.gz archive, or the http(s) URL of an archive
                       (default: the package this script is in, else the latest release, or
                       --version / FLAME_VERSION)
  --version TAG        v0.8 or newer, including release candidates, or latest (overrides FLAME_VERSION)
  --python-version V   Python version to install flamepy for (repeatable; default 3.11 3.12 3.13 3.14)
  --no-systemd         do not write units or log rotation rules, or start anything
  --force              replace an installation that is already there without asking (without it,
                       setup.sh asks, and with no terminal to ask on, stops)

Both head and worker installs include flmctl (admin CLI), flmping, flmexec and flmbench.

environment: FLAME_VERSION, FLAME_BASE_URL (release download base, for a mirror)

setup.sh writes conf/flame-cluster.yaml from FLAME_* settings, in the environment or in ./.env (the
environment wins), with these defaults: FLAME_CLUSTER_NAME=flame, FLAME_ENDPOINT=http://127.0.0.1:8080,
FLAME_RESREQ=cpu=1,mem=2g, FLAME_POLICIES="priority drf das",
FLAME_SHIMS=host, FLAME_MAX_EXECUTORS=128, FLAME_CACHE_ENDPOINT=grpc://127.0.0.1:9090,
FLAME_CACHE_ADVERTISE=lo, FLAME_CACHE_STORAGE=PREFIX/data/cache. FLAME_SYSTEM_RESOURCE (for example
cpu=2,mem=4g) holds that much CPU and memory back from executors for system daemons; it is unset by default.
cluster.storage is omitted and defaults to $FLAME_HOME/data (PREFIX/data).
Edit the file for anything else.
USAGE
}

SERVICE_SESSION_MANAGER=flame-session-manager
SERVICE_EXECUTOR_MANAGER=flame-executor-manager
SERVICE_OBJECT_CACHE=flame-object-cache
SYSTEMD_DIR="${FLAME_SYSTEMD_DIR:-/etc/systemd/system}"
SYSTEMCTL="${FLAME_SYSTEMCTL:-systemctl}"
LOGROTATE_DIR="${FLAME_LOGROTATE_DIR:-/etc/logrotate.d}"
LOGROTATE="${FLAME_LOGROTATE:-logrotate}"

join=0
prefix=/usr/local/flame
package=""
version=""
py_versions=""
systemd=1
force=0

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --join) join=1; shift ;;
            --prefix) [ $# -ge 2 ] || die "--prefix needs a directory"; prefix="$2"; shift 2 ;;
            --package) [ $# -ge 2 ] || die "--package needs a directory, archive or URL"; package="$2"; shift 2 ;;
            --version) [ $# -ge 2 ] || die "--version needs a tag"; version="$2"; shift 2 ;;
            --python-version) [ $# -ge 2 ] || die "--python-version needs a version"; py_versions="$py_versions $2"; shift 2 ;;
            --no-systemd) systemd=0; shift ;;
            --force) force=1; shift ;;
            -h | --help) usage; exit 0 ;;
            *) usage >&2; exit 2 ;;
        esac
    done
    [ -n "$py_versions" ] || py_versions="3.11 3.12 3.13 3.14"
    case "$prefix" in /*) ;; *) die "--prefix must be an absolute path" ;; esac
}

# --- the package -------------------------------------------------------------------------------

extract_archive() {
    mkdir -p "$work/x"
    tar -xzf "$1" -C "$work/x" || die "failed to extract $1"
    package_in "$work/x" || die "$1 does not hold a release package (one directory with bin/, wheels/ and PACKAGE_FORMAT)"
}

# acquire_package sets $pkg to a package directory.
acquire_package() {
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT INT TERM
    case "$package" in
        http://* | https://* | file://*)
            log "Downloading $package..."
            fetch_verified "$package" "$work/package.tar.gz"
            pkg="$(extract_archive "$work/package.tar.gz")"
            ;;
        "")
            if own="$(own_package)" && [ -z "$version" ] && [ -z "${FLAME_VERSION:-}" ]; then
                # run as <package>/sbin/setup.sh: install the package it came in
                pkg="$own"
            else
                detect_platform
                tag="$(resolve_tag "$version")"
                base="$(release_base "$tag")"
                archive="flame-$tag-$FLAME_OS-$FLAME_ARCH.tar.gz"
                log "Downloading Flame $tag ($FLAME_OS-$FLAME_ARCH)..."
                fetch_verified "$base/$archive" "$work/package.tar.gz"
                pkg="$(extract_archive "$work/package.tar.gz")"
            fi
            ;;
        *)
            if [ -d "$package" ]; then
                pkg="$(package_in "$package")" \
                    || die "$package is not a release package (expected PACKAGE_FORMAT, bin/ and wheels/, here or in its one subdirectory)"
            elif [ -f "$package" ]; then
                # A checksum next to the archive is verified; a bare archive is trusted.
                if [ -f "$package.sha256" ]; then
                    verify_checksum "$package" "$package.sha256"
                fi
                pkg="$(extract_archive "$package")"
            else
                die "--package $package: not a directory, an archive, or an http(s) URL"
            fi
            ;;
    esac
    check_package "$pkg"
    log "Using release package: $pkg ($(cat "$pkg/VERSION" 2>/dev/null || echo unknown version))"
}

# --- installing --------------------------------------------------------------------------------

# target_files lists the files this install writes, so an existing one is found before anything changes.
target_files() {
    printf '%s\n' "$prefix/conf/flame-cluster.yaml"
    [ "$systemd" -eq 1 ] && printf '%s\n' "$(logrotate_file)"
    for tool in flmctl flmping flmexec flmbench; do
        printf '%s\n' "$prefix/bin/$tool"
    done
    if [ "$join" -eq 0 ]; then
        printf '%s\n' "$prefix/bin/flame-session-manager"
        for manifest in "$pkg"/config/applications/*.yaml "$pkg"/config/applications/*.yml; do
            [ -f "$manifest" ] && printf '%s\n' "$prefix/conf/applications/$(basename "$manifest")"
        done
        [ "$systemd" -eq 1 ] && printf '%s\n' "$(unit_file "$SERVICE_SESSION_MANAGER")"
    else
        for binary in flame-executor-manager flame-object-cache flmping-service flmexec-service flmbox uv; do
            printf '%s\n' "$prefix/bin/$binary"
        done
        printf '%s\n' "$prefix/sbin/flmenv.sh"
        if [ "$systemd" -eq 1 ]; then
            printf '%s\n' "$(unit_file "$SERVICE_OBJECT_CACHE")" "$(unit_file "$SERVICE_EXECUTOR_MANAGER")"
        fi
    fi
}

# logrotate_file is shared by head and worker installs at one prefix, but separate across prefixes.
logrotate_file() {
    printf '%s/flame-%s\n' "$LOGROTATE_DIR" "$(printf '%s' "$prefix" | cksum | awk '{print $1}')"
}

# check_existing: when something this install would write already exists, ask before overwriting
# (--force answers yes); with no terminal to ask on, or a no, stop with nothing written.
check_existing() {
    [ "$force" -ne 1 ] || return 0
    target_files | while IFS= read -r file; do
        if [ -e "$file" ]; then
            echo "$file"
            break
        fi
    done > "$work/existing"
    existing="$(cat "$work/existing")"
    [ -n "$existing" ] || return 0
    log "$existing already exists: there is a Flame installation at $prefix."
    status=0
    confirm "Overwrite the existing installation?" || status=$?
    case "$status" in
        0) ;;
        1) die "not overwriting $existing; nothing was changed" ;;
        *) die "$existing already exists and there is no terminal to ask on; use --force to replace the installation" ;;
    esac
}

make_dirs() {
    mkdir -p "$prefix" 2>/dev/null || die "cannot create $prefix: run as root (sudo) or pass --prefix"
    for dir in bin sbin lib conf logs work wheels data/cache; do
        mkdir -p "$prefix/$dir"
    done
    chmod 0700 "$prefix/data"
}

install_bin() {
    [ -f "$pkg/bin/$1" ] || die "the package has no bin/$1"
    install -m 0755 "$pkg/bin/$1" "$prefix/bin/$1"
    log "  installed $1"
}

# install_python_sdk installs flamepy for each requested Python and sets $installed_versions.
install_python_sdk() {
    uv="$prefix/bin/uv"
    rm -rf "$prefix/wheels"
    mkdir -p "$prefix/wheels"
    cp "$pkg"/wheels/*.whl "$prefix/wheels/"
    wheel="$(ls "$prefix"/wheels/*.whl)"
    installed_versions=""
    for v in $py_versions; do
        log "  installing flamepy for Python $v..."
        if output="$(UV_CACHE_DIR="$prefix/data/cache/uv" "$uv" pip install --python "python$v" --prefix "$prefix" "$wheel" 2>&1)"; then
            installed_versions="$installed_versions $v"
        else
            case "$output" in
                *"No interpreter found"* | *"not found"* | *"Cannot find"*)
                    warn "Python $v is not available, skipping" ;;
                *) die "failed to install flamepy for Python $v: $output" ;;
            esac
        fi
    done
    installed_versions="${installed_versions# }"
    [ -n "$installed_versions" ] || die "failed to install flamepy: no Python interpreter found for $py_versions"
}

# default_python_version: the host's python3 when flamepy is installed for it, else the newest installed.
default_python_version() {
    host="$(python_version_of python3)"
    for v in $installed_versions; do
        if [ "$v" = "$host" ]; then
            printf '%s' "$host"
            return 0
        fi
    done
    newest_version "$installed_versions"
}

render_env() {
    template="$pkg/sbin/flmenv.sh.in"
    [ -f "$template" ] || template="$(flmenv_template)"
    render_flmenv "$template" "$prefix/sbin/flmenv.sh" "$prefix" "$installed_versions"
    log "  generated $prefix/sbin/flmenv.sh"
}

# write_config generates conf/flame-cluster.yaml from the FLAME_* settings, with defaults for what is unset.
write_config() {
    conf="$prefix/conf/flame-cluster.yaml"
    policies=""
    for policy in $(setting FLAME_POLICIES "priority drf das" | tr ',' ' '); do
        policies="$policies    - $policy
"
    done
    shims="$(setting FLAME_SHIMS host | tr ' ' ',' | sed 's/,,*/, /g')"
    system_resource="$(setting FLAME_SYSTEM_RESOURCE "")"
    system_line=""
    if [ -n "$system_resource" ]; then
        system_line="    system_resource: \"$system_resource\"
"
    fi
    mkdir -p "$prefix/conf"
    cat > "$conf" <<YAML
# Flame cluster configuration, generated by setup.sh from FLAME_* settings
---
cluster:
  name: "$(setting FLAME_CLUSTER_NAME flame)"
  endpoint: "$(setting FLAME_ENDPOINT http://127.0.0.1:8080)"
  resreq: "$(setting FLAME_RESREQ cpu=1,mem=2g)"
  policies:
${policies}  executors:
    shims: [$shims]
${system_line}  limits:
    node:
      max_executors: $(setting FLAME_MAX_EXECUTORS 128)
cache:
  endpoint: "$(setting FLAME_CACHE_ENDPOINT grpc://127.0.0.1:9090)"
  advertise: "$(setting FLAME_CACHE_ADVERTISE lo)"
  storage: "$(setting FLAME_CACHE_STORAGE "$prefix/data/cache")"
YAML
    log "  wrote $conf"
}

install_manifests() {
    mkdir -p "$prefix/conf/applications"
    for manifest in "$pkg"/config/applications/*.yaml "$pkg"/config/applications/*.yml; do
        [ -f "$manifest" ] || continue
        cp "$manifest" "$prefix/conf/applications/$(basename "$manifest")"
    done
}

# --- systemd -----------------------------------------------------------------------------------

unit_file() { printf '%s/%s.service' "$SYSTEMD_DIR" "$1"; }

write_unit() { # name description requires extra-env binary log
    {
        cat <<UNIT
[Unit]
Description=$2
Documentation=https://github.com/xflops-io/flame
After=network.target$3
Wants=network-online.target
UNIT
        [ -z "$3" ] || printf 'Requires=%s\n' "${3# }"
        cat <<UNIT

[Service]
Type=simple
Environment="RUST_LOG=info"
Environment="FLAME_HOME=$prefix"
UNIT
        [ -z "$4" ] || printf 'Environment="%s"\n' "$4"
        cat <<UNIT
WorkingDirectory=$prefix
ExecStart=$prefix/bin/$5 --config $prefix/conf/flame-cluster.yaml
StandardOutput=append:$prefix/logs/$6.log
StandardError=append:$prefix/logs/$6.log
Restart=on-failure
RestartSec=5s
LimitNOFILE=65536
UNIT
        [ "$5" != flame-object-cache ] || echo "MemoryMax=12G"
        cat <<UNIT

[Install]
WantedBy=multi-user.target
UNIT
    } > "$(unit_file "$1")"
}

write_units() {
    mkdir -p "$SYSTEMD_DIR"
    if [ "$join" -eq 0 ]; then
        write_unit "$SERVICE_SESSION_MANAGER" "Flame Session Manager" "" "" flame-session-manager fsm
        units="$SERVICE_SESSION_MANAGER"
    else
        write_unit "$SERVICE_OBJECT_CACHE" "Flame Object Cache" "" "" flame-object-cache foc
        write_unit "$SERVICE_EXECUTOR_MANAGER" "Flame Executor Manager" "" "FLAME_PYTHON_VERSION=$(default_python_version)" flame-executor-manager fem
        units="$SERVICE_OBJECT_CACHE $SERVICE_EXECUTOR_MANAGER"
    fi
    log "  wrote systemd units: $units"
}

# Bound retained daemon logs without restarting services that hold append-only file descriptors.
write_logrotate() {
    mkdir -p "$LOGROTATE_DIR"
    cat > "$(logrotate_file)" <<ROTATE
"$prefix/logs/*.log" {
    daily
    maxsize 100M
    rotate 7
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
ROTATE
    log "  wrote log rotation: $(logrotate_file)"
}

enable_units() {
    "$SYSTEMCTL" daemon-reload
    for unit in $units; do
        "$SYSTEMCTL" enable "$unit"
        # restart, not start: a rerun replaced the binaries of a running service
        "$SYSTEMCTL" restart "$unit"
        tries=0
        until "$SYSTEMCTL" is-active "$unit" >/dev/null 2>&1; do
            tries=$((tries + 1))
            [ "$tries" -le 15 ] || die "$unit did not become active; see journalctl -u $unit"
            sleep 1
        done
        log "  $unit is running"
    done
}

# --- installing: the flow ----------------------------------------------------------------------

install_node() {
    check_settings prefix FLAME_CLUSTER_NAME FLAME_ENDPOINT FLAME_RESREQ FLAME_POLICIES FLAME_SHIMS \
        FLAME_MAX_EXECUTORS FLAME_SYSTEM_RESOURCE FLAME_CACHE_ENDPOINT FLAME_CACHE_ADVERTISE FLAME_CACHE_STORAGE
    if [ "$systemd" -eq 1 ]; then
        need "$LOGROTATE"
    fi
    acquire_package
    check_existing
    log "Installing to $prefix..."
    make_dirs
    write_config
    for tool in flmctl flmping flmexec flmbench; do
        install_bin "$tool"
    done
    if [ "$join" -eq 0 ]; then
        install_bin flame-session-manager
        install_manifests
        # the head runs no Python application, but flmenv.sh and the unit need a version to name
        installed_versions=""
    else
        for binary in flame-executor-manager flame-object-cache flmping-service flmexec-service flmbox uv; do
            install_bin "$binary"
        done
        install_python_sdk
        render_env
    fi
    if [ "$systemd" -eq 1 ]; then
        if [ -z "${FLAME_SYSTEMD_DIR:-}" ]; then
            have "$SYSTEMCTL" || die "$SYSTEMCTL not found; use --no-systemd to install without services"
        fi
        write_units
        write_logrotate
        enable_units
    else
        log "Skipped systemd (--no-systemd). Run the binaries with:"
        if [ "$join" -eq 0 ]; then
            log "  FLAME_HOME=$prefix $prefix/bin/flame-session-manager --config $prefix/conf/flame-cluster.yaml"
        else
            log "  FLAME_HOME=$prefix $prefix/bin/flame-object-cache --config $prefix/conf/flame-cluster.yaml"
            log "  FLAME_HOME=$prefix $prefix/bin/flame-executor-manager --config $prefix/conf/flame-cluster.yaml"
        fi
    fi
    summary
}

summary() {
    log ""
    log "Flame is installed at $prefix."
    log "Cluster configuration: $prefix/conf/flame-cluster.yaml (generated from FLAME_* settings; edit it for more)."
    if [ "$join" -eq 0 ]; then
        log "Join workers with:"
        log "  curl -fsSL https://xflops.io/flame/setup.sh | sudo sh -s -- --join"
        log "Install a client with:"
        log "  curl -fsSL https://xflops.io/flame/sdk.sh | sh"
    else
        log "Environment: source $prefix/sbin/flmenv.sh"
    fi
}

main() {
    load_dotenv ./.env
    parse_args "$@"
    install_node
}

main "$@"
