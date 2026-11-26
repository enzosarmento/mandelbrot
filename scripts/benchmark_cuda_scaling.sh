#!/usr/bin/env sh
# Escalabilidade por resolucao em CUDA (512^2 ate 16384^2): avalia ponto de equilibrio PCIe vs GPU.
set -eu

export LC_ALL=C

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
RESOLUTIONS=${RESOLUTIONS:-"512 1024 2048 4096 8192 16384"}
MODES=${MODES:-"padrao seahorse"}
MEMORIES=${MEMORIES:-"pageable pinned"}
STRATEGY=${STRATEGY:-"2d"}
BLOCK_X=${BLOCK_X:-16}
BLOCK_Y=${BLOCK_Y:-16}
WARMUP=${WARMUP:-1}
RUNS_SMALL=${RUNS_SMALL:-5}
RUNS_LARGE=${RUNS_LARGE:-3}
RESULTS_FILE=${RESULTS_FILE:-"$ROOT_DIR/results/benchmark_cuda_resolucoes.csv"}
ENVIRONMENT_FILE=${ENVIRONMENT_FILE:-"$ROOT_DIR/results/environment_cuda.txt"}

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT HUP INT TERM

if [ ! -x "$ROOT_DIR/bin/mandelbrot_cuda" ]; then
    make -C "$ROOT_DIR" -f Makefile.cuda all >/dev/null
fi
make -C "$ROOT_DIR" -f Makefile.seq all >/dev/null
mkdir -p "$(dirname -- "$RESULTS_FILE")"

{
    echo ""
    echo "=== Benchmark CUDA: escalabilidade por resolucao ==="
    echo "Data: $(date -Is)"
    echo "Resolucoes: $RESOLUTIONS"
    echo "Modos: $MODES"
    echo "Estrategia: $STRATEGY | Bloco: ${BLOCK_X}x${BLOCK_Y}"
    echo "Memorias: $MEMORIES"
    echo "Repeticoes: $RUNS_SMALL (<=4096), $RUNS_LARGE (8192 e 16384; serial 16384 seahorse medido 1x e reutilizado)"
} >> "$ENVIRONMENT_FILE"

printf 'largura,altura,modo,repeticao,estrategia,memoria,block_x,block_y,threads_bloco,blocos_grade,bytes_matriz,t1_s,t_h2d_s,t_kernel_s,t_d2h_s,t_gpu_total_s,speedup_kernel,speedup_total,vazao_d2h_gbs,pct_transferencia\n' > "$RESULTS_FILE"

threads_bloco=$((BLOCK_X * BLOCK_Y))

for mode in $MODES; do
    case "$mode" in
        padrao)
            cuda_mode_flag=""
            seq_mode_flag="--no-symmetry"
            ;;
        seahorse)
            cuda_mode_flag="--seahorse"
            seq_mode_flag="--seahorse"
            ;;
        *)
            echo "ERRO: modo invalido '$mode' (use 'padrao' ou 'seahorse')." >&2
            exit 1
            ;;
    esac

    for res in $RESOLUTIONS; do
        if [ "$res" -le 4096 ]; then
            reps=$RUNS_SMALL
        else
            reps=$RUNS_LARGE
        fi
        bytes=$((res * res * 4))

        echo "Escalabilidade CUDA: modo=$mode, resolucao=${res}x${res}, reps=$reps, bloco=${BLOCK_X}x${BLOCK_Y}..."
        (
            cd "$TEMP_DIR"
            t1_cached=""

            for repetition in $(seq 1 "$reps"); do
                if [ "$mode" = "seahorse" ] && [ "$res" -ge 16384 ]; then
                    if [ -z "$t1_cached" ]; then
                        "$ROOT_DIR/bin/mandelbrot_seq" $seq_mode_flag --width "$res" --height "$res" > seq.log
                        rm -f mandelbrot.bin mandelbrot.ppm
                        t1_cached=$(awk '/Tempo de calculo \(T1\)/ { print $(NF - 1) }' seq.log)
                    fi
                    t1=$t1_cached
                else
                    "$ROOT_DIR/bin/mandelbrot_seq" $seq_mode_flag --width "$res" --height "$res" > seq.log
                    rm -f mandelbrot.bin mandelbrot.ppm
                    t1=$(awk '/Tempo de calculo \(T1\)/ { print $(NF - 1) }' seq.log)
                fi

                for mem in $MEMORIES; do
                    "$ROOT_DIR/bin/mandelbrot_cuda" $cuda_mode_flag --width "$res" --height "$res" \
                        --strategy "$STRATEGY" "--$mem" --block-x "$BLOCK_X" --block-y "$BLOCK_Y" \
                        --warmup "$WARMUP" --no-io > cuda.log

                    blocos_grade=$(awk -F'[()]' '/Configuracao de grade\/bloco:/ { split($4, a, " "); print a[1] }' cuda.log)
                    t_h2d=$(awk -F': ' '/Tempo H->D/ { print $2 }' cuda.log | awk '{print $1}')
                    t_kernel=$(awk -F': ' '/Tempo de Kernel/ { print $2 }' cuda.log | awk '{print $1}')
                    t_d2h=$(awk -F': ' '/Tempo D->H/ { print $2 }' cuda.log | awk '{print $1}')
                    t_gpu=$(awk -F': ' '/Tempo Total GPU/ { print $2 }' cuda.log | awk '{print $1}')
                    vazao=$(awk -F': ' '/Vazao D->H/ { print $2 }' cuda.log | awk '{print $1}')
                    pct_tx=$(awk -F': ' '/Parcela de transferencia/ { print $2 }' cuda.log | awk '{gsub(/%/, "", $1); print $1}')
                    sp_kernel=$(awk -v t1="$t1" -v tk="$t_kernel" 'BEGIN { printf "%.9f", t1 / tk }')
                    sp_total=$(awk -v t1="$t1" -v tt="$t_gpu" 'BEGIN { printf "%.9f", t1 / tt }')

                    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
                        "$res" "$res" "$mode" "$repetition" "$STRATEGY" "$mem" \
                        "$BLOCK_X" "$BLOCK_Y" "$threads_bloco" "$blocos_grade" "$bytes" \
                        "$t1" "$t_h2d" "$t_kernel" "$t_d2h" "$t_gpu" \
                        "$sp_kernel" "$sp_total" "$vazao" "$pct_tx" >> "$RESULTS_FILE"
                done
            done
        )
    done
done

echo "Escalabilidade CUDA gravada em $RESULTS_FILE"
