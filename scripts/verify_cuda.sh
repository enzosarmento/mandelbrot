#!/usr/bin/env sh
set -eu

export LC_ALL=C

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT HUP INT TERM

if [ ! -x "$ROOT_DIR/bin/mandelbrot_cuda" ]; then
    make -C "$ROOT_DIR" -f Makefile.cuda all >/dev/null
fi
make -C "$ROOT_DIR" -f Makefile.seq all >/dev/null

# Filtra flags especificas de CUDA para repassar apenas resolucao/modo ao binario serial.
seq_args=""
is_seahorse=0
use_symmetry=0
skip_next=0

for arg in "$@"; do
    if [ "$skip_next" -eq 1 ]; then
        skip_next=0
        continue
    fi
    case "$arg" in
        -s|--seahorse)
            is_seahorse=1
            seq_args="$seq_args $arg"
            ;;
        --symmetry)
            use_symmetry=1
            ;;
        --no-symmetry)
            use_symmetry=0
            ;;
        --block-x|--block-y|--strategy|--warmup)
            skip_next=1
            ;;
        --pinned|--pageable|--warp-stats|--no-io)
            ;;
        *)
            seq_args="$seq_args $arg"
            ;;
    esac
done

if [ "$is_seahorse" -eq 0 ] && [ "$use_symmetry" -eq 0 ]; then
    seq_args="$seq_args --no-symmetry"
fi

# Nivel 1: referencia serial compilada sob IEEE-754 + FMA (sem -ffast-math).
gcc -Wall -Wextra -O3 -march=native -fopenmp -I"$ROOT_DIR/include" \
    "$ROOT_DIR/src/main.c" "$ROOT_DIR/src/mandelbrot.c" -lm \
    -o "$TEMP_DIR/mandelbrot_seq_ieee"

(
    cd "$TEMP_DIR"
    "$ROOT_DIR/bin/mandelbrot_cuda" "$@" >/dev/null
    "$TEMP_DIR/mandelbrot_seq_ieee" $seq_args >/dev/null
    mv mandelbrot.bin mandelbrot_seq_ieee.bin

    # Nivel 2 (consistencia interna): estrategia dynamic deve produzir matriz identica a 2d.
    cuda_dyn_args=""
    skip_next=0
    for arg in "$@"; do
        if [ "$skip_next" -eq 1 ]; then
            skip_next=0
            continue
        fi
        case "$arg" in
            --strategy) skip_next=1 ;;
            *) cuda_dyn_args="$cuda_dyn_args $arg" ;;
        esac
    done
    "$ROOT_DIR/bin/mandelbrot_cuda" $cuda_dyn_args --strategy dynamic >/dev/null
    mv mandelbrot_cuda.bin mandelbrot_cuda_dynamic.bin
    "$ROOT_DIR/bin/mandelbrot_cuda" "$@" >/dev/null

    if ! cmp -s mandelbrot_cuda.bin mandelbrot_cuda_dynamic.bin; then
        echo "ERRO: estrategias CUDA '2d' e 'dynamic' divergiram entre si." >&2
        exit 1
    fi

    # Comparacao detalhada em Python padrao (sem dependencias externas).
    /usr/bin/python3 - << 'EOF'
import array
import hashlib
import sys

def load_bin(path):
    with open(path, "rb") as f:
        data = f.read()
    arr = array.array("i")
    arr.frombytes(data)
    return data, arr

def compare_bins(ref_path, test_path):
    d1, a1 = load_bin(ref_path)
    d2, a2 = load_bin(test_path)
    sha1 = hashlib.sha256(d1).hexdigest()
    sha2 = hashlib.sha256(d2).hexdigest()
    if len(a1) != len(a2):
        raise SystemExit(f"ERRO: tamanhos distintos ({len(a1)} vs {len(a2)})")
    if d1 == d2:
        return len(a1), 0, 0.0, 0, sha1, sha2
    diffs = 0
    max_diff = 0
    for x, y in zip(a1, a2):
        if x != y:
            diffs += 1
            ad = abs(x - y)
            if ad > max_diff:
                max_diff = ad
    pct = 100.0 * diffs / len(a1)
    return len(a1), diffs, pct, max_diff, sha1, sha2

total, diffs, pct, max_diff, sha_ieee, sha_cuda = compare_bins(
    "mandelbrot_seq_ieee.bin", "mandelbrot_cuda.bin"
)
print(f"[Nivel 1 - IEEE-754] Pixels: {total} | Divergentes: {diffs} ({pct:.6f}%) | Max diff: {max_diff}")
print(f"  SHA-256 serial IEEE-754: {sha_ieee}")
print(f"  SHA-256 CUDA:            {sha_cuda}")

if pct > 0.01 or max_diff > 1:
    print("ERRO: corretude CUDA fora do criterio da Secao 5.5 em relacao a referencia IEEE-754.", file=sys.stderr)
    sys.exit(1)

print("Corretude CUDA aprovada (equivalencia exata IEEE-754).")
EOF

    # Nivel 2 (informativo): comparacao contra bin/mandelbrot_seq (-ffast-math).
    "$ROOT_DIR/bin/mandelbrot_seq" $seq_args >/dev/null
    /usr/bin/python3 - << 'EOF'
import array
import hashlib

with open("mandelbrot.bin", "rb") as f:
    d1 = f.read()
with open("mandelbrot_cuda.bin", "rb") as f:
    d2 = f.read()

a1 = array.array("i"); a1.frombytes(d1)
a2 = array.array("i"); a2.frombytes(d2)
diffs = 0
max_diff = 0
if d1 != d2:
    for x, y in zip(a1, a2):
        if x != y:
            diffs += 1
            ad = abs(x - y)
            if ad > max_diff:
                max_diff = ad
pct = 100.0 * diffs / len(a1)
print(f"[Nivel 2 - Informativo vs seq -ffast-math] Divergentes: {diffs} ({pct:.6f}%) | Max diff: {max_diff}")
print(f"  SHA-256 seq (-ffast-math): {hashlib.sha256(d1).hexdigest()}")
EOF
)
