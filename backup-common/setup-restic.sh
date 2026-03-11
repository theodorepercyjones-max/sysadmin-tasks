#!/bin/bash
# One-time setup: install restic and configure S3 credentials inside a container
# Usage: ./setup-restic.sh <container-name> <restic-password>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/secrets.sh"

CONTAINER="$1"
RESTIC_PASSWORD="$2"

if [[ -z "$CONTAINER" || -z "$RESTIC_PASSWORD" ]]; then
    echo "Usage: $0 <container-name> <restic-password>"
    exit 1
fi

echo "==> Installing restic in ${CONTAINER}..."
incus exec "$CONTAINER" -- bash -c '
    if command -v restic &>/dev/null; then
        echo "restic already installed: $(restic version)"
    else
        apt-get update && apt-get install -y restic
    fi
'

echo "==> Writing credentials to /root/.restic-env..."
incus exec "$CONTAINER" -- bash -c "cat > /root/.restic-env << ENVEOF
export AWS_ACCESS_KEY_ID=${S3_ACCESS_KEY_ID}
export AWS_SECRET_ACCESS_KEY=${S3_SECRET_ACCESS_KEY}
export RESTIC_REPOSITORY=${S3_ENDPOINT}/${CONTAINER}
export RESTIC_PASSWORD=${RESTIC_PASSWORD}
ENVEOF
chmod 600 /root/.restic-env"

echo "==> Initializing restic repository..."
incus exec "$CONTAINER" -- bash -c '
    source /root/.restic-env
    restic init 2>&1 || echo "(repo may already be initialized)"
'

echo "==> Done. Setup complete for ${CONTAINER}."
