#!/bin/sh
set -eu

if [ -z "${OVMF_FD:-}" ] || [ ! -r "$OVMF_FD" ]; then
    echo "OVMF_FD must point to a readable OVMF firmware image (for example, enter the Nix dev shell)." >&2
    exit 1
fi

exec qemu-system-x86_64 \
    -cpu qemu64,+x2apic \
    -m 1G \
    -serial stdio \
    -boot d \
    -no-reboot \
    -no-shutdown \
    -bios "$OVMF_FD" \
    -cdrom "$1"
