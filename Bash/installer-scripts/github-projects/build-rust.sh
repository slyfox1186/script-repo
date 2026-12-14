#!/usr/bin/env bash

# Function to log messages
log() {
    echo "[INFO] $1"
}

# Function to handle errors
fail() {
    echo "[ERROR] $1"
    exit 1
}

install_rustc_fn() {
    get_rustc_ver=$(rustc --version | grep -Eo '[0-9\.]+' | head -n1)
    if [ "$get_rustc_ver" != "1.75.0" ]; then
        echo "Installing RustUp"
        curl -sS --proto "=https" --tlsv1.2 "https://sh.rustup.rs" | sh -s -- -y &>/dev/null
        source "$HOME/.cargo/env"
        if [[ -f "$HOME/.zshrc" ]]; then
            source "$HOME/.zshrc"
        else
            source "$HOME/.bashrc"
        fi
    fi
}

install_rustc_fn

cwd=$(mktemp -d -- /tmp/rust-build.XXXXXXXX) || exit 1
TMPDIR=$cwd
export TMPDIR
printf 'Build directory: %s\n' "$cwd" >&2
RUST_SRC_DIR="$cwd/rust"
log "Performing a shallow clone of the Rust repository..."
git clone --depth 1 "https://github.com/rust-lang/rust.git" "$RUST_SRC_DIR" || fail "Failed to perform a shallow clone."
cd "$RUST_SRC_DIR" || fail "Failed to change directory to the cloned repository."

# Create a config.toml
log "Creating a config.toml file..."
./x setup dist || fail "Failed to run './x setup'."

# Build the compiler
log "Building the compiler..."
./x build library || fail "Failed to build the compiler."

# rustup links to the sysroot, so installed toolchains must survive cleanup.
toolchains="${RUSTUP_HOME:-$HOME/.rustup}/local"
mkdir -p "$toolchains" || exit 1
linked=false
for stage in stage0-sysroot stage1 stage2; do
    [[ -x build/host/$stage/bin/rustc ]] || continue
    name=${stage%-sysroot}
    cp -aL -- "build/host/$stage" "$toolchains/" || fail "Cannot save $name"
    rustup toolchain link "$name" "$toolchains/$stage" || fail "Cannot link $name"
    linked=true
done
[[ $linked == true ]] || fail "No Rust toolchain built. Check $cwd."

cd /tmp || exit 1
rm -rf -- "$cwd"
log "Rust compiler installation and build process completed successfully."
