#!/usr/bin/env sh
set -eu

export LC_ALL=C

# Exemplos:
#   RUNS=5 ./scripts/benchmark_cuda.sh
#   MODE_ARGS="--seahorse" RUNS=5 ./scripts/benchmark_cuda.sh
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
RUNS=${RUNS:-5}
MODE_ARGS=${MODE_ARGS:-""}
WARMUP=${WARMUP:-1}
NVCC_BIN=${NVCC:-"$(command -v nvcc 2>/dev/null || echo /home/enzosarmento/miniconda3/envs/cuda-mandelbrot/bin/nvcc)"}

if [ -z "${MODE_NAME:-}" ]; then
    case " $MODE_ARGS " in
        *" --seahorse "*) MODE_NAME=seahorse ;;
        *) MODE_NAME=padrao ;;
    esac
fi

BLOCK_GEOMS_2D=${BLOCK_GEOMS_2D:-"8x4 8x8 16x8 16x16 32x4 32x8 32x16 32x32 128x1 256x1"}
BLOCK_GEOMS_COMPARE=${BLOCK_GEOMS_COMPARE:-"8x8 16x16 32x8 32x16 256x1"}
SYMMETRY_GEOMS=${SYMMETRY_GEOMS:-"8x8 16x16 32x8"}

RESULTS_FILE=${RESULTS_FILE:-"$ROOT_DIR/results/benchmark_cuda_${MODE_NAME}.csv"}
SIMETRIA_FILE=${SIMETRIA_FILE:-"$ROOT_DIR/results/benchmark_cuda_simetria.csv"}
WARP_STATS_FILE=${WARP_STATS_FILE:-"$ROOT_DIR/results/warp_stats_cuda.csv"}
IO_FILE=${IO_FILE:-"$ROOT_DIR/results/benchmark_cuda_io.csv"}
ENVIRONMENT_FILE=${ENVIRONMENT_FILE:-"$ROOT_DIR/results/environment_cuda.txt"}
COLLECT_SYMMETRY=${COLLECT_SYMMETRY:-1}
COLLECT_WARP_STATS=${COLLECT_WARP_STATS:-1}
COLLECT_IO=${COLLECT_IO:-1}

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT HUP INT TERM

if [ ! -x "$ROOT_DIR/bin/mandelbrot_cuda" ]; then
    make -C "$ROOT_DIR" -f Makefile.cuda all >/dev/null
fi
make -C "$ROOT_DIR" -f Makefile.seq all >/dev/null
mkdir -p "$(dirname -- "$RESULTS_FILE")"

{
    echo ""
    echo "=== Benchmark CUDA: $MODE_NAME ==="
    echo "Data: $(date -Is)"
    echo "Sistema: $(uname -a)"
    echo "Compilador C: $(gcc --version | sed -n '1p')"
    if [ -x "$NVCC_BIN" ]; then
        echo "Compilador CUDA: $("$NVCC_BIN" --version | tr '\n' ' ')"
    fi
    if command -v nvidia-smi >/dev/null 2>&1; then
        echo "--- GPU (nvidia-smi) ---"
        nvidia-smi --query-gpu=name,compute_cap,memory.total,driver_version,pci.bus_id,clocks.max.sm,clocks.max.mem,pcie.link.gen.max,pcie.link.width.max --format=csv
    fi
    echo "Geometrias 2d pageable: $BLOCK_GEOMS_2D"
    echo "Geometrias comparativas (pinned / dynamic): $BLOCK_GEOMS_COMPARE"
    echo "Warmup descartado por execucao: $WARMUP"
    echo "Repeticoes: $RUNS"
    "$ROOT_DIR/bin/mandelbrot_cuda" --width 64 --height 64 --warmup 0 --no-io | sed -n '/Dispositivo GPU:/p'
    if command -v lscpu >/dev/null 2>&1; then
        lscpu
    fi
} >> "$ENVIRONMENT_FILE"

printf 'modo,repeticao,estrategia,memoria,simetria,block_x,block_y,threads_bloco,blocos_grade,ocupacao_teorica,t1_s,t_h2d_s,t_kernel_s,t_d2h_s,t_gpu_total_s,speedup_kernel,speedup_total,vazao_d2h_gbs,pct_transferencia\n' > "$RESULTS_FILE"

if [ "$MODE_NAME" = "padrao" ]; then
    seq_mode_args="--no-symmetry"
else
    seq_mode_args="$MODE_ARGS"
fi

run_and_record() {
    out_csv=$1
    modo_label=$2
    rep=$3
    strat=$4
    mem=$5
    sym_label=$6
    sym_flag=$7
    bx=$8
    by=$9
    t1=${10}

    "$ROOT_DIR/bin/mandelbrot_cuda" $MODE_ARGS $sym_flag \
        --strategy "$strat" "--$mem" --block-x "$bx" --block-y "$by" \
        --warmup "$WARMUP" --no-io > cuda.log

    threads_bloco=$((bx * by))
    blocos_grade=$(awk -F'[()]' '/Configuracao de grade\/bloco:/ { split($4, a, " "); print a[1] }' cuda.log)
    ocupacao=$(awk '/Blocos ativos teoricos/ { gsub(/[^0-9.]/, "", $NF); print $NF }' cuda.log)
    t_h2d=$(awk -F': ' '/Tempo H->D/ { print $2 }' cuda.log | awk '{print $1}')
    t_kernel=$(awk -F': ' '/Tempo de Kernel/ { print $2 }' cuda.log | awk '{print $1}')
    t_d2h=$(awk -F': ' '/Tempo D->H/ { print $2 }' cuda.log | awk '{print $1}')
    t_gpu=$(awk -F': ' '/Tempo Total GPU/ { print $2 }' cuda.log | awk '{print $1}')
    vazao=$(awk -F': ' '/Vazao D->H/ { print $2 }' cuda.log | awk '{print $1}')
    pct_tx=$(awk -F': ' '/Parcela de transferencia/ { print $2 }' cuda.log | awk '{gsub(/%/, "", $1); print $1}')
    sp_kernel=$(awk -v t1="$t1" -v tk="$t_kernel" 'BEGIN { printf "%.9f", t1 / tk }')
    sp_total=$(awk -v t1="$t1" -v tt="$t_gpu" 'BEGIN { printf "%.9f", t1 / tt }')

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$modo_label" "$rep" "$strat" "$mem" "$sym_label" "$bx" "$by" \
        "$threads_bloco" "$blocos_grade" "$ocupacao" \
        "$t1" "$t_h2d" "$t_kernel" "$t_d2h" "$t_gpu" \
        "$sp_kernel" "$sp_total" "$vazao" "$pct_tx" >> "$out_csv"
}

for repetition in $(seq 1 "$RUNS"); do
    echo "Executando repeticao $repetition de $RUNS para $MODE_NAME..."
    (
        cd "$TEMP_DIR"
        "$ROOT_DIR/bin/mandelbrot_seq" $seq_mode_args > sequencial.log
        t1=$(awk '/Tempo de calculo \(T1\)/ { print $(NF - 1) }' sequencial.log)

        # 1) Varredura de geometrias de bloco em 2d + pageable
        for geom in $BLOCK_GEOMS_2D; do
            bx=${geom%x*}
            by=${geom#*x}
            run_and_record "$RESULTS_FILE" "$MODE_NAME" "$repetition" \
                "2d" "pageable" "nao" "--no-symmetry" "$bx" "$by" "$t1"
        done

        # 2) Comparativo pinned vs pageable e dynamic vs 2d
        for geom in $BLOCK_GEOMS_COMPARE; do
            bx=${geom%x*}
            by=${geom#*x}
            run_and_record "$RESULTS_FILE" "$MODE_NAME" "$repetition" \
                "2d" "pinned" "nao" "--no-symmetry" "$bx" "$by" "$t1"
            run_and_record "$RESULTS_FILE" "$MODE_NAME" "$repetition" \
                "dynamic" "pageable" "nao" "--no-symmetry" "$bx" "$by" "$t1"
            run_and_record "$RESULTS_FILE" "$MODE_NAME" "$repetition" \
                "dynamic" "pinned" "nao" "--no-symmetry" "$bx" "$by" "$t1"
        done
    )
done

# Serie com simetria axial no modo padrao (comparacao com OpenMP da Etapa 1)
if [ "$MODE_NAME" = "padrao" ] && [ "$COLLECT_SYMMETRY" -eq 1 ]; then
    printf 'modo,repeticao,estrategia,memoria,simetria,block_x,block_y,threads_bloco,blocos_grade,ocupacao_teorica,t1_s,t_h2d_s,t_kernel_s,t_d2h_s,t_gpu_total_s,speedup_kernel,speedup_total,vazao_d2h_gbs,pct_transferencia\n' > "$SIMETRIA_FILE"
    for repetition in $(seq 1 "$RUNS"); do
        echo "Executando serie com simetria (repeticao $repetition de $RUNS)..."
        (
            cd "$TEMP_DIR"
            "$ROOT_DIR/bin/mandelbrot_seq" > sequencial_sym.log
            t1_sym=$(awk '/Tempo de calculo \(T1\)/ { print $(NF - 1) }' sequencial_sym.log)
            for geom in $SYMMETRY_GEOMS; do
                bx=${geom%x*}
                by=${geom#*x}
                run_and_record "$SIMETRIA_FILE" "padrao_simetria" "$repetition" \
                    "2d" "pageable" "sim" "--symmetry" "$bx" "$by" "$t1_sym"
                run_and_record "$SIMETRIA_FILE" "padrao_simetria" "$repetition" \
                    "2d" "pinned" "sim" "--symmetry" "$bx" "$by" "$t1_sym"
            done
        )
    done
    echo "Resultados com simetria gravados em $SIMETRIA_FILE"
fi

# Estatisticas deterministicas de divergencia de warps e balanceamento inter-blocos
if [ "$COLLECT_WARP_STATS" -eq 1 ]; then
    if [ ! -f "$WARP_STATS_FILE" ]; then
        printf 'modo,block_x,block_y,threads_bloco,warps_ativos,warps_divergentes,pct_warps_divergentes,eficiencia_warp_pct,perda_divergencia_pct,flb_warp_pct,custo_bloco_max,custo_bloco_min,custo_bloco_medio,flb_blocos_pct,razao_blocos\n' > "$WARP_STATS_FILE"
    else
        # Remove entradas antigas do mesmo modo para permitir reexecucoes limpas
        awk -F, -v m="$MODE_NAME" 'NR==1 || $1 != m' "$WARP_STATS_FILE" > "$TEMP_DIR/warp_tmp.csv"
        mv "$TEMP_DIR/warp_tmp.csv" "$WARP_STATS_FILE"
    fi

    echo "Coletando estatisticas de warps e blocos para $MODE_NAME..."
    (
        cd "$TEMP_DIR"
        for geom in $BLOCK_GEOMS_2D; do
            bx=${geom%x*}
            by=${geom#*x}
            "$ROOT_DIR/bin/mandelbrot_cuda" $MODE_ARGS --block-x "$bx" --block-y "$by" \
                --warmup 0 --warp-stats --no-io > warp.log
            threads_bloco=$((bx * by))
            warps_ativos=$(awk -F': ' '/Warps ativos totais:/ { split($2, a, " "); print a[1] }' warp.log)
            warps_div=$(awk -F': ' '/Warps ativos totais:/ { gsub(/.*divergentes: /, "", $0); split($0, a, " "); print a[1] }' warp.log)
            pct_div=$(awk '/Warps ativos totais:/ { v = $NF; gsub(/[^0-9.]/, "", v); print v }' warp.log)
            eff_warp=$(awk '/Eficiencia intra-warp/ { v = $NF; gsub(/[^0-9.]/, "", v); print v }' warp.log)
            perda_warp=$(awk '/Perda por divergencia/ { v = $NF; gsub(/[^0-9.]/, "", v); print v }' warp.log)
            flb_warp=$(awk '/FLB medio intra-warp/ { v = $NF; gsub(/[^0-9.]/, "", v); print v }' warp.log)
            custo_line=$(awk -F': ' '/Custo critico inter-blocos/ { print $2 }' warp.log)
            cmax=$(printf '%s' "$custo_line" | awk -F' / ' '{print $1}')
            cmin=$(printf '%s' "$custo_line" | awk -F' / ' '{print $2}')
            cavg=$(printf '%s' "$custo_line" | awk -F' / ' '{print $3}')
            flb_blk=$(awk '/FLB inter-blocos/ { v = $NF; gsub(/[^0-9.]/, "", v); print v }' warp.log)
            raz_blk=$(awk -F': ' '/Razao inter-blocos/ { print $2 }' warp.log)
            printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
                "$MODE_NAME" "$bx" "$by" "$threads_bloco" \
                "$warps_ativos" "$warps_div" "$pct_div" "$eff_warp" "$perda_warp" \
                "$flb_warp" "$cmax" "$cmin" "$cavg" "$flb_blk" "$raz_blk" >> "$WARP_STATS_FILE"
        done
    )
    echo "Estatisticas de warps gravadas em $WARP_STATS_FILE"
fi

# Medicao separada do custo de E/S em disco (.bin + .ppm)
if [ "$COLLECT_IO" -eq 1 ]; then
    if [ ! -f "$IO_FILE" ]; then
        printf 'modo,repeticao,t_gpu_total_s,t_io_s\n' > "$IO_FILE"
    else
        awk -F, -v m="$MODE_NAME" 'NR==1 || $1 != m' "$IO_FILE" > "$TEMP_DIR/io_tmp.csv"
        mv "$TEMP_DIR/io_tmp.csv" "$IO_FILE"
    fi
    echo "Medindo custo separado de E/S (.bin + .ppm) para $MODE_NAME..."
    (
        cd "$TEMP_DIR"
        for repetition in $(seq 1 "$RUNS"); do
            "$ROOT_DIR/bin/mandelbrot_cuda" $MODE_ARGS --block-x 16 --block-y 16 --warmup "$WARMUP" > io.log
            t_gpu=$(awk -F': ' '/Tempo Total GPU/ { print $2 }' io.log | awk '{print $1}')
            t_io=$(awk -F': ' '/Tempo de E\/S/ { print $2 }' io.log | awk '{print $1}')
            printf '%s,%s,%s,%s\n' "$MODE_NAME" "$repetition" "$t_gpu" "$t_io" >> "$IO_FILE"
        done
    )
    echo "Tempos de E/S gravados em $IO_FILE"
fi

echo "Resultados CUDA gravados em $RESULTS_FILE"
echo "Ambiente registrado em $ENVIRONMENT_FILE"
