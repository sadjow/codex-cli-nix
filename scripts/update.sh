#!/usr/bin/env bash
set -euo pipefail

readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly NC='\033[0m'

readonly GITHUB_REPO="openai/codex"
readonly NPM_REGISTRY_URL="https://registry.npmjs.org"
readonly NPM_PACKAGE_NAME="@openai/codex"
# The alpha that `npm install @openai/codex@alpha` would install.
readonly NPM_DIST_TAGS_URL="${NPM_REGISTRY_URL}/-/package/${NPM_PACKAGE_NAME}/dist-tags"
readonly ALPHA_VERSION_PATTERN='^[0-9]+\.[0-9]+\.[0-9]+-alpha\.[0-9]+(\.[0-9]+)*$'
readonly GITHUB_RELEASE_BASE="https://github.com/${GITHUB_REPO}/releases/download"

readonly NATIVE_PLATFORMS=("aarch64-apple-darwin" "x86_64-apple-darwin" "x86_64-unknown-linux-musl" "aarch64-unknown-linux-musl")
readonly NODE_PLATFORMS=("darwin-arm64" "darwin-x64" "linux-x64" "linux-arm64")
# Intel macOS is best effort, so a release without its files is still packaged.
readonly OPTIONAL_PLATFORMS=("x86_64-apple-darwin" "darwin-x64")

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

get_current_version() {
    sed -n 's/.*version = "\([^"]*\)".*/\1/p' package.nix | head -1 || echo "unknown"
}

get_latest_version() {
    local tag
    tag=$(gh release view --repo "$GITHUB_REPO" --json tagName -q '.tagName' 2>/dev/null || echo "")
    if [ -z "$tag" ]; then
        log_error "Failed to fetch latest version from GitHub"
        exit 1
    fi
    echo "$tag" | sed 's/^rust-v//'
}

get_current_alpha_version() {
    jq -r .version alpha.json
}

get_latest_alpha_version() {
    local version
    version=$(curl -fsSL --retry 3 --max-time 30 "$NPM_DIST_TAGS_URL" | jq -r '.alpha // empty') || true
    if [[ ! $version =~ $ALPHA_VERSION_PATTERN ]]; then
        log_error "Failed to fetch latest alpha version from npm: '$version'" >&2
        exit 1
    fi
    echo "$version"
}

is_optional_platform() {
    local platform
    for platform in "${OPTIONAL_PLATFORMS[@]}"; do
        [ "$platform" = "$1" ] && return 0
    done
    return 1
}

# Only a 404 means that the file was not published. Any other failure can be
# temporary and must stop the update instead of dropping the platform.
is_unpublished() {
    local status
    status=$(curl -sIL --retry 3 --max-time 30 -o /dev/null -w '%{http_code}' "$1") || return 1
    [ "$status" = 404 ]
}

# Prints the hash, or null for an optional platform that the release leaves out.
fetch_platform_hash() {
    local platform="$1"
    local url="$2"

    local hash
    hash=$(nix-prefetch-url "$url" 2>/dev/null | tail -1) || true
    if [ -z "$hash" ] && is_optional_platform "$platform" && is_unpublished "$url"; then
        hash=null
    fi
    echo "$hash" | tr -d '\n'
}

fetch_native_hash() {
    local version="$1"
    local platform="$2"
    fetch_platform_hash "$platform" "${GITHUB_RELEASE_BASE}/rust-v${version}/codex-package-${platform}.tar.zst"
}

fetch_npm_hash() {
    local version="$1"
    local url="${NPM_REGISTRY_URL}/${NPM_PACKAGE_NAME}/-/codex-${version}.tgz"

    local hash
    hash=$(nix-prefetch-url "$url" 2>/dev/null | tail -1)
    echo "$hash" | tr -d '\n'
}

fetch_node_optional_dep_hash() {
    local version="$1"
    local platform="$2"
    fetch_platform_hash "$platform" "${GITHUB_RELEASE_BASE}/rust-v${version}/codex-npm-${platform}-${version}.tgz"
}

update_package_version() {
    local version="$1"
    sed -i.bak "s/version = \".*\"/version = \"$version\"/" package.nix
}

update_npm_hash() {
    local hash="$1"
    local temp_file
    temp_file=$(mktemp)
    awk -v hash="$hash" '
        /npmTarball = / { in_tarball_block=1 }
        in_tarball_block && /fetchurl/ { in_fetchurl_block=1 }
        in_fetchurl_block && /sha256 = / {
            sub(/sha256 = "[^"]*"/, "sha256 = \"" hash "\"")
            in_tarball_block=0
            in_fetchurl_block=0
        }
        in_tarball_block && /^[[:space:]]*else/ { in_tarball_block=0 }
        { print }
    ' package.nix > "$temp_file"
    mv "$temp_file" package.nix
}

update_native_hash() {
    local platform="$1"
    local hash="$2"
    local temp_file
    temp_file=$(mktemp)

    awk -v platform="$platform" -v hash="$hash" '
        /nativeHashes = \{/ { in_native_block=1 }
        in_native_block && $0 ~ "\"" platform "\"" {
            sub(/= ("[^"]*"|null)/, "= " (hash == "null" ? hash : "\"" hash "\""))
        }
        in_native_block && /\};/ { in_native_block=0 }
        { print }
    ' package.nix > "$temp_file"
    mv "$temp_file" package.nix
}

update_node_optional_dep_hash() {
    local platform="$1"
    local hash="$2"
    local temp_file
    temp_file=$(mktemp)

    awk -v platform="$platform" -v hash="$hash" '
        /nodeOptionalDepHashes = \{/ { in_block=1 }
        in_block && $0 ~ "\"" platform "\"" {
            sub(/= ("[^"]*"|null)/, "= " (hash == "null" ? hash : "\"" hash "\""))
        }
        in_block && /\};/ { in_block=0 }
        { print }
    ' package.nix > "$temp_file"
    mv "$temp_file" package.nix
}

warn_if_unpublished() {
    if [ "$2" = null ]; then
        log_warn "  This release has no $1 file; it will not install on that platform"
    fi
}

cleanup_backup_files() {
    rm -f package.nix.bak
}

update_to_version() {
    local new_version="$1"

    log_info "Updating to version $new_version..."

    update_package_version "$new_version"

    log_info "Fetching native package hashes..."
    for platform in "${NATIVE_PLATFORMS[@]}"; do
        log_info "  Fetching hash for $platform..."
        local native_hash
        native_hash=$(fetch_native_hash "$new_version" "$platform")
        if [ -z "$native_hash" ]; then
            log_error "Failed to fetch native hash for $platform"
            mv package.nix.bak package.nix
            exit 1
        fi
        warn_if_unpublished "$platform" "$native_hash"
        log_info "  $platform: $native_hash"
        update_native_hash "$platform" "$native_hash"
    done

    log_info "Fetching npm tarball hash..."
    local npm_hash
    npm_hash=$(fetch_npm_hash "$new_version")
    if [ -z "$npm_hash" ]; then
        log_error "Failed to fetch npm tarball hash"
        mv package.nix.bak package.nix
        exit 1
    fi
    log_info "NPM tarball hash: $npm_hash"
    update_npm_hash "$npm_hash"

    log_info "Fetching node platform-specific dependency hashes..."
    for node_platform in "${NODE_PLATFORMS[@]}"; do
        log_info "  Fetching hash for $node_platform..."
        local node_dep_hash
        node_dep_hash=$(fetch_node_optional_dep_hash "$new_version" "$node_platform")
        if [ -z "$node_dep_hash" ]; then
            log_error "Failed to fetch node optional dep hash for $node_platform"
            mv package.nix.bak package.nix
            exit 1
        fi
        warn_if_unpublished "$node_platform" "$node_dep_hash"
        log_info "  $node_platform: $node_dep_hash"
        update_node_optional_dep_hash "$node_platform" "$node_dep_hash"
    done

    cleanup_backup_files

    # The lock is published with the version bump, so the builds must use it.
    update_flake_lock

    log_info "Verifying builds..."

    log_info "  Building codex (native)..."
    if ! nix build .#codex; then
        log_error "Native build verification failed"
        return 1
    fi

    log_info "  Building codex-node..."
    if ! nix build .#codex-node; then
        log_error "Node build verification failed"
        return 1
    fi

    log_info "✅ All builds successful!"
    return 0
}

# The alpha shares flake.lock with the stable packages, so it must build with the
# lock they use instead of refreshing it.
update_alpha_to_version() {
    local new_version="$1"

    log_info "Updating the alpha to version $new_version..."

    local hashes='{}'
    local platform native_hash
    for platform in "${NATIVE_PLATFORMS[@]}"; do
        log_info "  Fetching hash for $platform..."
        native_hash=$(fetch_native_hash "$new_version" "$platform")
        if [ -z "$native_hash" ]; then
            log_error "Failed to fetch native hash for $platform"
            exit 1
        fi
        warn_if_unpublished "$platform" "$native_hash"
        log_info "  $platform: $native_hash"
        hashes=$(jq --arg platform "$platform" --arg hash "$native_hash" \
            '.[$platform] = (if $hash == "null" then null else $hash end)' <<< "$hashes")
    done

    local previous_release
    previous_release=$(cat alpha.json)
    jq -n --arg version "$new_version" --argjson nativeHashes "$hashes" \
        '{version: $version, nativeHashes: $nativeHashes}' > alpha.json

    log_info "Building codex-alpha..."
    if ! nix build .#codex-alpha; then
        log_error "Alpha build verification failed"
        printf '%s\n' "$previous_release" > alpha.json
        exit 1
    fi
}

ensure_in_repository_root() {
    if [ ! -f "flake.nix" ] || [ ! -f "package.nix" ]; then
        log_error "flake.nix or package.nix not found. Please run this script from the repository root."
        exit 1
    fi
}

ensure_required_tools_installed() {
    command -v nix >/dev/null 2>&1 || { log_error "nix is required but not installed."; exit 1; }
    command -v nix-prefetch-url >/dev/null 2>&1 || { log_error "nix-prefetch-url is required but not installed."; exit 1; }
    command -v curl >/dev/null 2>&1 || { log_error "curl is required but not installed."; exit 1; }
    command -v gh >/dev/null 2>&1 || { log_error "gh (GitHub CLI) is required but not installed."; exit 1; }
}

print_usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --version VERSION  Update to specific version"
    echo "  --alpha           Update the codex-alpha package instead of the stable ones"
    echo "  --check           Only check for updates, don't apply"
    echo "  --help            Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0                    # Update to latest version"
    echo "  $0 --check            # Check if update is available"
    echo "  $0 --version 0.92.0   # Update to specific version"
    echo "  $0 --alpha            # Update codex-alpha to the latest alpha"
}

parse_arguments() {
    local target_version=""
    local check_only=false
    local alpha=false

    while [[ $# -gt 0 ]]; do
        case $1 in
            --version)
                target_version="$2"
                shift 2
                ;;
            --check)
                check_only=true
                shift
                ;;
            --alpha)
                alpha=true
                shift
                ;;
            --help)
                print_usage
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                print_usage
                exit 1
                ;;
        esac
    done

    echo "$target_version|$check_only|$alpha"
}

update_flake_lock() {
    if command -v nix >/dev/null 2>&1; then
        log_info "Updating flake.lock..."
        nix flake update
    fi
}

show_changes() {
    echo ""
    log_info "Changes made:"
    git diff --stat package.nix alpha.json flake.lock 2>/dev/null || true
}

main() {
    ensure_in_repository_root
    ensure_required_tools_installed

    local args
    args=$(parse_arguments "$@")
    local target_version
    target_version=$(echo "$args" | cut -d'|' -f1)
    local check_only
    check_only=$(echo "$args" | cut -d'|' -f2)
    local alpha
    alpha=$(echo "$args" | cut -d'|' -f3)

    local current_version latest_version
    if [ "$alpha" = true ]; then
        command -v jq >/dev/null 2>&1 || { log_error "jq is required but not installed."; exit 1; }
        current_version=$(get_current_alpha_version)
        latest_version=${target_version:-$(get_latest_alpha_version)}
    else
        current_version=$(get_current_version)
        latest_version=$(get_latest_version)
        if [ -n "$target_version" ]; then
            latest_version="$target_version"
        fi
    fi

    log_info "Current version: $current_version"
    log_info "Latest version: $latest_version"

    if [ "$current_version" = "$latest_version" ]; then
        log_info "Already up to date!"
        exit 0
    fi

    if [ "$check_only" = true ]; then
        log_info "Update available: $current_version → $latest_version"
        exit 1
    fi

    if [ "$alpha" = true ]; then
        update_alpha_to_version "$latest_version"
        log_info "Successfully updated codex-alpha from $current_version to $latest_version"
    else
        update_to_version "$latest_version"
        log_info "Successfully updated codex from $current_version to $latest_version"
    fi

    show_changes
}

main "$@"
