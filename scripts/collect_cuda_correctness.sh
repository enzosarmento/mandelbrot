#!/usr/bin/env sh
# Registra a verificacao de corretude CUDA em CSV para inclusao no relatorio.
set -eu

export LC_ALL=C

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WIDTH=${WIDTH:-4096}
HEIGHT=${HEIGHT:-4096}
CASES=${CASES:-"padrao seahorse"}
RESULTS_FILE=${RESULTS_FILE:-"$ROOT_DIR/results/corretude_cuda.csv"}
NVCC_BIN=${NVCC:-"$(command -v nvcc 2>/dev/null || echo /home/enzosarmento/miniconda3/envs/cuda-mandelbrot/bin/nvcc)"}
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT HUP INT TERM

if [ ! -x "$ROOT_DIR/bin/mandelbrot_cuda" ]; then
    make -C "$ROOT_DIR" -f Makefile.cuda all >/dev/null
fi
make -C "$ROOT_DIR" -f Makefile.seq all >/dev/null
mkdir -p "$(dirname -- "$RESULTS_FILE")"

# Referencias seriais IEEE-754 (com FMA e estrita sem FMA)
gcc -Wall -Wextra -O3 -march=native -fopenmp -I"$ROOT_DIR/include" \
    "$ROOT_DIR/src/main.c" "$ROOT_DIR/src/mandelbrot.c" -lm \
    -o "$TEMP_DIR/mandelbrot_seq_ieee_fma"

gcc -Wall -Wextra -O3 -ffp-contract=off -fopenmp -I"$ROOT_DIR/include" \
    "$ROOT_DIR/src/main.c" "$ROOT_DIR/src/mandelbrot.c" -lm \
    -o "$TEMP_DIR/mandelbrot_seq_ieee_strict"

# Se nvcc estiver disponivel, compila variante --fmad=false temporaria para diagnostico.
HAS_NVCC=0
if [ -x "$NVCC_BIN" ]; then
    HAS_NVCC=1
    "$NVCC_BIN" -ccbin g++ -O3 -arch=sm_86 --fmad=false --cudart static \
        -I"$ROOT_DIR/include" "$ROOT_DIR/src/main_cuda.cu" "$ROOT_DIR/src/mandelbrot.c" \
        -lm -o "$TEMP_DIR/mandelbrot_cuda_nofmad"
fi

printf 'caso,largura,altura,max_iter,simetria,estrategia,memoria,block_x,block_y,referencia,igualdade_exata,pixels_divergentes,percentual_divergente,max_diferenca_iteracao,criterio_secao_5_5,sha256_referencia,sha256_cuda\n' > "$RESULTS_FILE"

eval_and_record() {
    case_name=$1
    max_iter=$2
    sym_label=$3
    strat=$4
    mem=$5
    bx=$6
    by=$7
    ref_label=$8
    ref_bin=$9
    test_bin=${10}

    /usr/bin/python3 - "$case_name" "$WIDTH" "$HEIGHT" "$max_iter" "$sym_label" \
        "$strat" "$mem" "$bx" "$by" "$ref_label" "$ref_bin" "$test_bin" >> "$RESULTS_FILE" << 'EOF'
import array
import hashlib
import sys

(case_name, w, h, max_iter, sym_label, strat, mem, bx, by,
 ref_label, ref_path, test_path) = sys.argv[1:]

with open(ref_path, "rb") as f:
    d1 = f.read()
with open(test_path, "rb") as f:
    d2 = f.read()

sha1 = hashlib.sha256(d1).hexdigest()
sha2 = hashlib.sha256(d2).hexdigest()
total = int(w) * int(h)

if d1 == d2:
    eq = "sim"
    diffs = 0
    max_diff = 0
else:
    eq = "nao"
    a1 = array.array("i"); a1.frombytes(d1)
    a2 = array.array("i"); a2.frombytes(d2)
    diffs = 0
    max_diff = 0
    for x, y in zip(a1, a2):
        if x != y:
            diffs += 1
            ad = abs(x - y)
            if ad > max_diff:
                max_diff = ad

pct = 100.0 * diffs / total
passed = "aprovado" if (pct <= 0.01 and max_diff <= 1) else "excede_ffast_math"
print(f"{case_name},{w},{h},{max_iter},{sym_label},{strat},{mem},{bx},{by},{ref_label},{eq},{diffs},{pct:.6f},{max_diff},{passed},{sha1},{sha2}")
EOF
}

(
    cd "$TEMP_DIR"
    for case_name in $CASES; do
        case "$case_name" in
            padrao)
                max_iter=1000
                mode_flag=""
                seq_nosym_args="--no-symmetry --width $WIDTH --height $HEIGHT"
                ;;
            seahorse)
                max_iter=5000
                mode_flag="--seahorse"
                seq_nosym_args="--seahorse --width $WIDTH --height $HEIGHT"
                ;;
            *)
                echo "ERRO: CASES aceita apenas 'padrao' e/ou 'seahorse'." >&2
                exit 1
                ;;
        esac

        "$TEMP_DIR/mandelbrot_seq_ieee_fma" $seq_nosym_args >/dev/null
        mv mandelbrot.bin "ref_ieee_fma_${case_name}.bin"

        "$TEMP_DIR/mandelbrot_seq_ieee_strict" $seq_nosym_args >/dev/null
        mv mandelbrot.bin "ref_ieee_strict_${case_name}.bin"

        "$ROOT_DIR/bin/mandelbrot_seq" $seq_nosym_args >/dev/null
        mv mandelbrot.bin "ref_ffast_${case_name}.bin"

        # 1) CUDA fmad=true (padrao) vs IEEE-754 + FMA
        for cfg in "2d:pageable:16:16" "2d:pageable:32:8" "2d:pageable:8:8" "dynamic:pageable:16:16" "2d:pinned:16:16"; do
            strat=$(printf '%s' "$cfg" | cut -d: -f1)
            mem=$(printf '%s' "$cfg" | cut -d: -f2)
            bx=$(printf '%s' "$cfg" | cut -d: -f3)
            by=$(printf '%s' "$cfg" | cut -d: -f4)
            "$ROOT_DIR/bin/mandelbrot_cuda" $mode_flag --width "$WIDTH" --height "$HEIGHT" \
                --strategy "$strat" "--$mem" --block-x "$bx" --block-y "$by" >/dev/null
            eval_and_record "$case_name" "$max_iter" "nao" "$strat" "$mem" "$bx" "$by" \
                "serial_ieee_fma" "ref_ieee_fma_${case_name}.bin" "mandelbrot_cuda.bin"
            if [ "$cfg" = "2d:pageable:16:16" ]; then
                eval_and_record "$case_name" "$max_iter" "nao" "$strat" "$mem" "$bx" "$by" \
                    "serial_repo_ffastmath" "ref_ffast_${case_name}.bin" "mandelbrot_cuda.bin"
            fi
        done

        # 2) Simetria no modo padrao
        if [ "$case_name" = "padrao" ]; then
            "$TEMP_DIR/mandelbrot_seq_ieee_fma" --width "$WIDTH" --height "$HEIGHT" >/dev/null
            mv mandelbrot.bin "ref_ieee_fma_sym.bin"
            "$ROOT_DIR/bin/mandelbrot_cuda" --width "$WIDTH" --height "$HEIGHT" \
                --strategy 2d --pageable --block-x 16 --block-y 16 --symmetry >/dev/null
            eval_and_record "padrao" "$max_iter" "sim" "2d" "pageable" 16 16 \
                "serial_ieee_fma" "ref_ieee_fma_sym.bin" "mandelbrot_cuda.bin"
        fi

        # 3) Diagnostico IEEE-754 estrito (--fmad=false vs -ffp-contract=off)
        if [ "$HAS_NVCC" -eq 1 ]; then
            "$TEMP_DIR/mandelbrot_cuda_nofmad" $mode_flag --width "$WIDTH" --height "$HEIGHT" \
                --strategy 2d --pageable --block-x 16 --block-y 16 >/dev/null
            eval_and_record "$case_name" "$max_iter" "nao" "2d_nofmad" "pageable" 16 16 \
                "serial_ieee_strict" "ref_ieee_strict_${case_name}.bin" "mandelbrot_cuda.bin"
        fi

        # 4) Diagnostico interno entre compilacoes seriais CPU (IEEE-754 vs -ffast-math)
        eval_and_record "$case_name" "$max_iter" "nao" "cpu_ieee_vs_ffast" "host" 1 1 \
            "serial_repo_ffastmath" "ref_ffast_${case_name}.bin" "ref_ieee_fma_${case_name}.bin"
    done
)

echo "Corretude CUDA registrada em $RESULTS_FILE"
