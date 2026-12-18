#!/bin/sh
# Check that a release binary runs on the runtime image (Debian 12 /
# distroless cc-debian12): it may only link glibc, libm and libgcc_s, and may
# not need a glibc symbol newer than 2.36.
set -eu
binary="$1"
needed="$(objdump -p "$binary" | awk '/NEEDED/ {print $2}')"
echo "$needed" | sed 's/^/needs /'
if echo "$needed" | grep -vqE '^(libc|libm|libgcc_s|ld-linux.*)\.so'; then
    echo "unexpected shared library" >&2
    exit 1
fi
highest="$(objdump -T "$binary" | grep -o 'GLIBC_[0-9][0-9.]*' | sort -uV | tail -n1)"
echo "highest glibc symbol version: $highest"
if [ "$(printf '%s\nGLIBC_2.36\n' "$highest" | sort -V | tail -n1)" != GLIBC_2.36 ]; then
    echo "needs a glibc newer than the runtime's 2.36" >&2
    exit 1
fi
"$binary" --version
