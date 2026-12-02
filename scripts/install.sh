#!/usr/bin/env bash
set -euo pipefail

no_service=0
for arg in "$@"; do
  case "$arg" in
    --no-service) no_service=1 ;;
    -h|--help) echo "Usage: $0 [--no-service]"; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ! -f "$repo_root/package.json" || ! -f "$repo_root/package-lock.json" ]]; then
  echo "Expected package.json and package-lock.json in $repo_root" >&2
  exit 1
fi
echo "Installing FarmPal from $repo_root"

service_skip=
if (( no_service )); then
  service_skip='--no-service was supplied'
elif (( EUID != 0 )); then
  service_skip='the installer is running without root privileges'
elif ! command -v systemctl >/dev/null; then
  service_skip='systemctl is unavailable'
fi
if [[ -n "$service_skip" ]]; then
  echo "Warning: Skipping service setup because $service_skip." >&2
fi

as_root() {
  if (( EUID == 0 )); then
    "$@"
  elif command -v sudo >/dev/null; then
    sudo -- "$@"
  else
    echo "Root or sudo is required to install missing system packages." >&2
    return 1
  fi
}

package_installed() {
  [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) == installed ]]
}

node_is_supported() {
  local version
  version=$(node -v 2>/dev/null) || return 1
  [[ "$version" =~ ^v([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 20 ))
}

echo "Checking system prerequisites"
missing_packages=()
command -v git >/dev/null || missing_packages+=(git)
command -v curl >/dev/null || missing_packages+=(curl)
# Native npm dependencies use node-gyp and link against libsystemd on Linux.
for package in ca-certificates build-essential python3 libsystemd-dev; do
  package_installed "$package" || missing_packages+=("$package")
done
if (( ${#missing_packages[@]} > 0 )); then
  echo "Updating apt package lists"
  as_root apt-get update
  echo "Installing system packages: ${missing_packages[*]}"
  as_root apt-get install -y "${missing_packages[@]}"
else
  echo "System packages are already installed"
fi

if ! node_is_supported; then
  echo "Configuring the NodeSource Node.js 20.x repository"
  curl -fsSL https://deb.nodesource.com/setup_20.x | as_root bash
  echo "Installing Node.js"
  as_root apt-get install -y nodejs
  hash -r
fi
if ! node_is_supported; then
  echo "Node.js 20 or newer is required on PATH." >&2
  exit 1
fi
if ! command -v npm >/dev/null; then
  echo "Updating apt package lists and installing npm"
  as_root apt-get update
  as_root apt-get install -y npm
fi
echo "Using Node.js $(node -v)"

prepare_checkout() (
  cd -- "$1"
  local stamp=.install-stamp pending=.install-build-pending
  local run_ci=0 run_build=0 newer_source=
  if [[ ! -d node_modules || ! -f "$stamp" || package-lock.json -nt "$stamp" ]]; then
    run_ci=1
  fi
  if [[ ! -f dist/index.js || ! -f "$stamp" || -e "$pending" ]]; then
    run_build=1
  else
    newer_source=$(find src -newer "$stamp" -print -quit)
    [[ -z "$newer_source" ]] || run_build=1
  fi

  # Preserve the build decision if npm ci advances the stamp or a build fails.
  if (( run_build )); then
    touch -- "$pending"
  fi
  if (( run_ci )); then
    echo "Running npm ci in $PWD"
    rm -f -- "$stamp"
    npm ci --include=dev
    touch -- "$stamp"
  else
    echo "Dependencies are up to date in $PWD"
  fi
  if (( run_build )); then
    echo "Running npm run build in $PWD"
    npm run build
    # tsc does not copy .sql assets; HAL init reads dist/hal/migration.sql and
    # silently disables HAL when it is missing (2026-12-02 audit, container run).
    if [[ -f src/hal/migration.sql ]]; then
      echo "Copying src/hal/migration.sql into dist/hal/"
      mkdir -p dist/hal
      cp -f -- src/hal/migration.sql dist/hal/migration.sql
    fi
    echo "Building the HAL UI bundle (served dashboard)"
    npm run hal:ui:build
    echo "Building the Control Center web bundle"
    npm run web:install
    npm run web:build
    touch -- "$stamp"
    rm -f -- "$pending"
  else
    echo "Build is up to date in $PWD"
  fi
)

prepare_checkout "$repo_root"

install_dir=/opt/farmpal
if [[ -z "$service_skip" ]]; then
  if id farmpal >/dev/null 2>&1; then
    echo "System user farmpal already exists"
  else
    echo "Creating system user farmpal"
    useradd --system --user-group --home-dir "$install_dir" --no-create-home \
      --shell /usr/sbin/nologin farmpal
  fi

  if [[ ! -e "$install_dir" ]]; then
    (
      echo "Copying FarmPal to a staging directory for $install_dir"
      staging=$(mktemp -d /opt/.farmpal-install.XXXXXXXX)
      trap 'rm -rf -- "$staging"' EXIT
      shopt -s dotglob nullglob
      for entry in "$repo_root"/*; do
        case "${entry##*/}" in
          .git|node_modules|.install-stamp|.install-build-pending) continue ;;
        esac
        cp -a -- "$entry" "$staging/"
      done
      prepare_checkout "$staging"
      echo "Publishing the built checkout at $install_dir"
      chmod 0755 "$staging"
      mv -T -- "$staging" "$install_dir"
    )
  else
    echo "Using existing installation at $install_dir"
  fi

  echo "Creating FarmPal runtime directories in $install_dir"
  install -d -o farmpal -g farmpal -m 0755 -- \
    "$install_dir/data" "$install_dir/logs" "$install_dir/backups"
  if [[ -e "$install_dir/farmpal.env" ]]; then
    echo "Keeping existing $install_dir/farmpal.env"
  elif [[ -f "$install_dir/.env" ]]; then
    echo "Linking $install_dir/farmpal.env to the existing .env"
    ln -s -- .env "$install_dir/farmpal.env"
  else
    echo "Creating $install_dir/farmpal.env from .env.example"
    install -m 0600 -- "$install_dir/.env.example" "$install_dir/farmpal.env"
    # Docker is not part of the default install, so the service would refuse to
    # start with CONTAINER_RUNTIME=auto (the default). Pick the host runtime the
    # onboarding wizard would choose, and say so in the file.
    cat >> "$install_dir/farmpal.env" <<'ENVEOF'

# Runtime: no Docker is installed by this script, so run FarmPal directly on
# the host (same choice the onboarding wizard makes for host runtime).
CONTAINER_RUNTIME=host
FFT_NANO_ALLOW_HOST_RUNTIME=1
ENVEOF
  fi

  echo "Installing farmpal.service"
  install -m 0644 -- "$repo_root/systemd/farmpal.service" /etc/systemd/system/
  for unit in farmpal-backup.service farmpal-backup.timer; do
    if [[ -f "$repo_root/systemd/$unit" ]]; then
      echo "Installing $unit"
      install -m 0644 -- "$repo_root/systemd/$unit" /etc/systemd/system/
    fi
  done
  if [[ -f "$repo_root/logrotate.d/farmpal" ]]; then
    echo "Installing the logrotate configuration"
    install -m 0644 -- "$repo_root/logrotate.d/farmpal" /etc/logrotate.d/farmpal
  fi

  echo "Reloading systemd units"
  systemctl daemon-reload
  echo "Enabling farmpal.service at boot"
  systemctl enable farmpal.service
fi

echo "Next steps when service setup is complete"
echo "  1. Edit $install_dir/farmpal.env"
echo "  2. Run sudo systemctl start farmpal"
echo "  3. Open http://127.0.0.1:3392"
