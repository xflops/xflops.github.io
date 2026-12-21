#!/bin/sh
# Install the Flame client: the tools flmctl, flmping, flmexec and flmbench, and the Python SDK flamepy.
#
#   curl -fsSL https://xflops.io/flame/sdk.sh | sh
#   curl -fsSL https://xflops.io/flame/sdk.sh | sh -s -- --prefix /opt/flame-client --version v0.8.0
#
# See docs/designs/RFE683-script-install/FS.md. POSIX sh; no root needed for the default prefix.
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
usage: sdk.sh [--prefix DIR] [--version TAG] [--python-version V]... [--force]

  --prefix DIR         where bin/, lib/, wheels/, examples/ and sbin/flmenv.sh go (default $HOME/.flame)
  --version TAG        v0.8 or newer, including release candidates, or latest (overrides FLAME_VERSION)
  --python-version V   Python version to install flamepy for (repeatable; default 3.11 3.12 3.13 3.14);
                       flmenv.sh selects the one that matches the python3 you run
  --force              replace a client that is already there without asking (without it, sdk.sh asks,
                       and with no terminal to ask on, stops)

environment: FLAME_VERSION, FLAME_BASE_URL (release download base, for a mirror)

sdk.sh writes PREFIX/flame.yaml only from FLAME_ENDPOINT (and FLAME_CACHE_ENDPOINT), set in the
environment or in ./.env (the environment wins). There are no defaults: with no FLAME_ENDPOINT it writes
no configuration, and the tools report what is missing.
USAGE
}

prefix="${HOME:-}/.flame"
version=""
py_versions=""
force=0
while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) [ $# -ge 2 ] || die "--prefix needs a directory"; prefix="$2"; shift 2 ;;
        --version) [ $# -ge 2 ] || die "--version needs a tag"; version="$2"; shift 2 ;;
        --python-version) [ $# -ge 2 ] || die "--python-version needs a version"; py_versions="$py_versions $2"; shift 2 ;;
        --force) force=1; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
case "$prefix" in /*) ;; *) die "--prefix must be an absolute path (is HOME set?)" ;; esac
[ -n "$py_versions" ] || py_versions="3.11 3.12 3.13 3.14"

# install_flamepy SPEC: install flamepy for every requested Python that exists and set $installed.
install_flamepy() {
    installed=""
    for v in $py_versions; do
        log "  installing for Python $v..."
        if have uv; then
            if output="$(uv pip install --python "python$v" --prefix "$prefix" "$1" 2>&1)"; then
                installed="$installed $v"
            else
                case "$output" in
                    *"No interpreter found"* | *"not found"* | *"Cannot find"*)
                        warn "Python $v is not available, skipping" ;;
                    *) die "failed to install $1 for Python $v: $output" ;;
                esac
            fi
        elif have "python$v"; then
            "python$v" -m pip --version >/dev/null 2>&1 \
                || die "pip is required to install $1: install uv (https://astral.sh/uv) or pip for python$v"
            "python$v" -m pip install --prefix "$prefix" "$1" || die "failed to install $1 for Python $v"
            installed="$installed $v"
        else
            warn "Python $v is not available, skipping"
        fi
    done
    installed="${installed# }"
    [ -n "$installed" ] || die "failed to install $1: no Python interpreter found for $py_versions"
}

main() {
    load_dotenv ./.env
    check_settings FLAME_ENDPOINT FLAME_CACHE_ENDPOINT
    # run as <package>/sbin/sdk.sh, it installs the tools and the SDK the package carries
    local_package=""
    if own="$(own_package)" && [ -z "$version" ] && [ -z "${FLAME_VERSION:-}" ]; then
        local_package="$own"
        check_package "$local_package"
        tag="$(cat "$local_package/VERSION")"
    else
        detect_platform
        tag="$(resolve_tag "$version")"
        base="$(release_base "$tag")"
        suffix="$tag-$FLAME_OS-$FLAME_ARCH"
    fi

    # the client configuration is written only when FLAME_ENDPOINT says where the cluster is
    conf=""
    [ -z "$(setting FLAME_ENDPOINT "")" ] || conf="$prefix/flame.yaml"

    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT INT TERM
    if [ "$force" -ne 1 ]; then
        for file in "$prefix/bin/flmctl" "$prefix/bin/flmping" "$prefix/bin/flmexec" "$prefix/bin/flmbench" "$prefix/sbin/flmenv.sh" "$prefix/examples" "$prefix/wheels" "$conf"; do
            [ -n "$file" ] && [ -e "$file" ] || continue
            log "$file already exists: there is a Flame client at $prefix."
            status=0
            confirm "Overwrite the existing client?" || status=$?
            case "$status" in
                0) break ;;
                1) die "not overwriting $file; nothing was changed" ;;
                *) die "$file already exists and there is no terminal to ask on; use --force to replace the client" ;;
            esac
        done
    fi
    mkdir -p "$prefix/bin" "$prefix/sbin" \
        || die "cannot create $prefix: pass --prefix with a directory you can write"

    # src is the package: the one this script is in, or the downloaded and verified package archive of
    # the release (the same archive setup.sh installs)
    if [ -n "$local_package" ]; then
        src="$local_package"
        log "Using the client in $src..."
    else
        name="flame-$suffix"
        log "Downloading Flame $tag..."
        fetch_verified "$base/$name.tar.gz" "$work/$name.tar.gz"
        tar -xzf "$work/$name.tar.gz" -C "$work" || die "cannot unpack $name.tar.gz"
        src="$work/$name"
        [ -f "$src/PACKAGE_FORMAT" ] || die "$name.tar.gz has no $name package directory"
        check_package "$src"
    fi
    for tool in flmctl flmping flmexec flmbench uv; do
        [ -f "$src/bin/$tool" ] || die "the client has no bin/$tool"
    done
    [ -d "$src/examples" ] || die "the client has no examples"
    flamepy="$(find "$src/wheels" -name '*.whl' 2>/dev/null | head -n 1)"
    [ -n "$flamepy" ] || die "the client has no flamepy wheel"

    # everything is checked before anything is installed
    # the client tools and uv (which runs the examples)
    for tool in flmctl flmping flmexec flmbench uv; do
        install -m 0755 "$src/bin/$tool" "$prefix/bin/$tool"
        log "  installed $prefix/bin/$tool"
    done
    # the examples go to <prefix>/examples, replacing an earlier copy
    rm -rf "$prefix/examples"
    cp -R "$src/examples" "$prefix/examples"
    log "  installed $prefix/examples"

    # the wheel stays in <prefix>/wheels, as setup.sh keeps it, and is installed from there
    rm -rf "$prefix/wheels"
    mkdir -p "$prefix/wheels"
    cp "$flamepy" "$prefix/wheels/"
    flamepy="$prefix/wheels/$(basename "$flamepy")"
    log "Installing $(basename "$flamepy")..."
    install_flamepy "$flamepy"

    # sbin/flmenv.sh: the package's template, rendered for this prefix and the Pythons flamepy went into
    template="$src/sbin/flmenv.sh.in"
    [ -f "$template" ] || template="$(flmenv_template)"
    render_flmenv "$template" "$prefix/sbin/flmenv.sh" "$prefix" "$installed"
    log "  generated $prefix/sbin/flmenv.sh"
    if [ -n "$conf" ]; then
        {
            echo "# Flame client configuration, generated by sdk.sh from FLAME_* settings"
            echo "---"
            echo "current-context: flame"
            echo "contexts:"
            echo "  - name: flame"
            echo "    cluster:"
            echo "      endpoint: \"$(setting FLAME_ENDPOINT "")\""
            if [ -n "$(setting FLAME_CACHE_ENDPOINT "")" ]; then
                echo "    cache:"
                echo "      endpoint: \"$(setting FLAME_CACHE_ENDPOINT "")\""
            fi
        } > "$conf"
        log "  wrote $conf"
    fi

    log ""
    log "The Flame client is installed at $prefix."
    log "Put it on your environment:  source $prefix/sbin/flmenv.sh"
    log ""
    if [ -n "$conf" ]; then
        log "Client configuration: $conf (from FLAME_ENDPOINT; flmctl reads ~/.flame/flame.yaml)."
    else
        log "No client configuration was written (FLAME_ENDPOINT is not set). Tell the client where the"
        log "cluster is: set FLAME_ENDPOINT (and FLAME_CACHE_ENDPOINT) in the environment or in ./.env and"
        log "run sdk.sh again, or create ~/.flame/flame.yaml:"
        log "  current-context: flame"
        log "  contexts:"
        log "    - name: flame"
        log "      cluster:"
        log "        endpoint: \"http://<head>:8080\""
        log "      cache:"
        log "        endpoint: \"grpc://<worker>:9090\""
        log "Until you configure one, the tools and flamepy report an error."
    fi
}

main
