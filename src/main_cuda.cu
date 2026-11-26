#include <cuda_runtime.h>
#include <math.h>
#include <time.h>

#include "mandelbrot.h"

#define CUDA_CHECK(call)                                                     \
    do {                                                                     \
        cudaError_t err__ = (call);                                          \
        if (err__ != cudaSuccess) {                                          \
            fprintf(stderr, "Erro CUDA em %s:%d (%s): %s\n", __FILE__,       \
                    __LINE__, #call, cudaGetErrorString(err__));             \
            return EXIT_FAILURE;                                             \
        }                                                                    \
    } while (0)

typedef struct {
    double re_min;
    double im_min;
    double re_step;
    double im_step;
    int width;
    int height;
    int limit_y;
    int max_iter;
    int is_symmetric;
} MandelbrotParams;

/* Parametros de geometria e dominio em memoria constante (broadcast com cache). */
__constant__ MandelbrotParams d_params;

/*
 * Calcula o escape-time de um ponto complexo c = (c_re, c_im) em dupla precisao,
 * preservando a verificacao analitica do cardioide e bulbo principal de mandelbrot.c.
 */
__device__ __forceinline__ int compute_pixel_device(double c_re, double c_im, int max_iter) {
    double q = (c_re - 0.25) * (c_re - 0.25) + c_im * c_im;
    if (q * (q + (c_re - 0.25)) <= 0.25 * c_im * c_im ||
        (c_re + 1.0) * (c_re + 1.0) + c_im * c_im <= 0.0625) {
        return max_iter;
    }

    double z_re = 0.0, z_im = 0.0;
    double z_re2 = 0.0, z_im2 = 0.0;
    int iter = 0;

    while ((z_re2 + z_im2) <= 4.0 && iter < max_iter) {
        double next_z_im = 2.0 * z_re * z_im + c_im;
        z_re = z_re2 - z_im2 + c_re;
        z_im = next_z_im;

        z_re2 = z_re * z_re;
        z_im2 = z_im * z_im;
        iter++;
    }

    return iter;
}

/*
 * Kernel 2D estatico: mapeia 1 pixel por thread em grade 2D.
 * Threads adjacentes em x escrevem posicoes contiguas de memoria (coalescencia).
 */
__global__ void mandelbrot_kernel_2d(int32_t * __restrict__ iterations) {
    int px = blockIdx.x * blockDim.x + threadIdx.x;
    int py = blockIdx.y * blockDim.y + threadIdx.y;

    if (px >= d_params.width || py >= d_params.limit_y) {
        return;
    }

    double c_re = d_params.re_min + (double)px * d_params.re_step;
    double c_im = d_params.im_min + (double)py * d_params.im_step;
    int iter = compute_pixel_device(c_re, c_im, d_params.max_iter);

    iterations[(size_t)py * d_params.width + px] = iter;

    if (d_params.is_symmetric) {
        int mirror_py = d_params.height - 1 - py;
        iterations[(size_t)mirror_py * d_params.width + px] = iter;
    }
}

/*
 * Kernel dinamico com blocos persistentes e fila global de tiles via atomicAdd.
 * Mitiga o desbalanceamento entre blocos em regioes heterogeneas do fractal.
 */
__global__ void mandelbrot_kernel_dynamic(int32_t * __restrict__ iterations,
                                          int * __restrict__ d_next_tile,
                                          int tiles_x, int total_tiles) {
    __shared__ int s_tile_idx;

    while (true) {
        if (threadIdx.x == 0 && threadIdx.y == 0) {
            s_tile_idx = atomicAdd(d_next_tile, 1);
        }
        __syncthreads();

        int tile_idx = s_tile_idx;
        if (tile_idx >= total_tiles) {
            break;
        }

        int tile_y = tile_idx / tiles_x;
        int tile_x = tile_idx - tile_y * tiles_x;

        int px = tile_x * blockDim.x + threadIdx.x;
        int py = tile_y * blockDim.y + threadIdx.y;

        if (px < d_params.width && py < d_params.limit_y) {
            double c_re = d_params.re_min + (double)px * d_params.re_step;
            double c_im = d_params.im_min + (double)py * d_params.im_step;
            int iter = compute_pixel_device(c_re, c_im, d_params.max_iter);

            iterations[(size_t)py * d_params.width + px] = iter;

            if (d_params.is_symmetric) {
                int mirror_py = d_params.height - 1 - py;
                iterations[(size_t)mirror_py * d_params.width + px] = iter;
            }
        }
        __syncthreads();
    }
}

static double wall_time_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static int pixel_in_cardioid_or_bulb(double c_re, double c_im) {
    double q = (c_re - 0.25) * (c_re - 0.25) + c_im * c_im;
    return (q * (q + (c_re - 0.25)) <= 0.25 * c_im * c_im ||
            (c_re + 1.0) * (c_re + 1.0) + c_im * c_im <= 0.0625);
}

/*
 * Diagnostico pos-execucao (fora da janela cronometrada): avalia a divergencia
 * intra-warp e o desbalanceamento inter-blocos conforme a geometria do bloco.
 */
static void compute_warp_and_block_stats(const int32_t *iterations,
                                         const MandelbrotParams *p,
                                         int bx, int by, int warp_size) {
    int grid_x = (p->width + bx - 1) / bx;
    int grid_y = (p->limit_y + by - 1) / by;
    int threads_per_block = bx * by;
    int warps_per_block = (threads_per_block + warp_size - 1) / warp_size;

    long long total_warps = 0;
    long long divergent_warps = 0;
    long long active_lane_iters = 0;
    long long simt_lane_slots = 0;
    double flb_warp_sum = 0.0;

    long long total_blocks = (long long)grid_x * grid_y;
    long long block_work_max = 0;
    long long block_work_min = -1;
    double block_work_sum = 0.0;

    for (int by_idx = 0; by_idx < grid_y; by_idx++) {
        for (int bx_idx = 0; bx_idx < grid_x; bx_idx++) {
            long long block_critical_work = 0;

            for (int w = 0; w < warps_per_block; w++) {
                int start_tid = w * warp_size;
                int end_tid = start_tid + warp_size;
                if (end_tid > threads_per_block) {
                    end_tid = threads_per_block;
                }

                int w_min = -1;
                int w_max = 0;
                long long w_sum = 0;
                int active_threads = 0;

                for (int tid = start_tid; tid < end_tid; tid++) {
                    int tx = tid % bx;
                    int ty = tid / bx;
                    int px = bx_idx * bx + tx;
                    int py = by_idx * by + ty;

                    if (px >= p->width || py >= p->limit_y) {
                        continue;
                    }

                    int work = iterations[(size_t)py * p->width + px];
                    if (work >= p->max_iter) {
                        double c_re = p->re_min + (double)px * p->re_step;
                        double c_im = p->im_min + (double)py * p->im_step;
                        if (pixel_in_cardioid_or_bulb(c_re, c_im)) {
                            work = 0;
                        }
                    }

                    if (w_min < 0 || work < w_min) w_min = work;
                    if (work > w_max) w_max = work;
                    w_sum += work;
                    active_threads++;
                }

                if (active_threads > 0) {
                    total_warps++;
                    active_lane_iters += w_sum;
                    simt_lane_slots += (long long)warp_size * w_max;
                    block_critical_work += w_max;

                    if (w_max > w_min) {
                        divergent_warps++;
                        flb_warp_sum += (double)(w_max - w_min) / (double)w_max;
                    }
                }
            }

            if (block_work_min < 0 || block_critical_work < block_work_min) {
                block_work_min = block_critical_work;
            }
            if (block_critical_work > block_work_max) {
                block_work_max = block_critical_work;
            }
            block_work_sum += (double)block_critical_work;
        }
    }

    double warp_eff = (simt_lane_slots > 0)
                          ? ((double)active_lane_iters / (double)simt_lane_slots)
                          : 1.0;
    double warp_div_loss = 1.0 - warp_eff;
    double frac_divergent_warps = (total_warps > 0)
                                      ? ((double)divergent_warps / (double)total_warps)
                                      : 0.0;
    double flb_warp_mean = (total_warps > 0) ? (flb_warp_sum / (double)total_warps) : 0.0;
    double block_work_avg = (total_blocks > 0) ? (block_work_sum / (double)total_blocks) : 0.0;
    double flb_blocks = (block_work_max > 0)
                            ? ((double)(block_work_max - block_work_min) / (double)block_work_max)
                            : 0.0;
    double imbalance_blocks = (block_work_avg > 0.0)
                                  ? ((double)block_work_max / block_work_avg)
                                  : 1.0;

    printf("--- ESTATISTICAS DE WARPS E BLOCOS ---\n");
    printf("Warps ativos totais: %lld (divergentes: %lld | %.2f%%)\n",
           total_warps, divergent_warps, frac_divergent_warps * 100.0);
    printf("Eficiencia intra-warp (SIMT): %.4f (%.2f%%)\n", warp_eff, warp_eff * 100.0);
    printf("Perda por divergencia intra-warp: %.4f (%.2f%%)\n",
           warp_div_loss, warp_div_loss * 100.0);
    printf("FLB medio intra-warp: %.4f (%.2f%%)\n",
           flb_warp_mean, flb_warp_mean * 100.0);
    printf("Custo critico inter-blocos (max/min/medio em passos): %lld / %lld / %.1f\n",
           block_work_max, block_work_min < 0 ? 0LL : block_work_min, block_work_avg);
    printf("FLB inter-blocos ((W_max - W_min) / W_max): %.4f (%.2f%%)\n",
           flb_blocks, flb_blocks * 100.0);
    printf("Razao inter-blocos (W_max / W_avg): %.4f\n", imbalance_blocks);
}

static void print_usage(const char *prog) {
    printf("Uso: %s [opcoes]\n", prog);
    printf("Opcoes:\n");
    printf("  -s, --seahorse        Aproxima o Vale dos Cavalos-Marinhos (5000 iteracoes)\n");
    printf("  -w, --width <N>       Largura da imagem (padrao: %d)\n", WIDTH);
    printf("  -h, --height <N>      Altura da imagem (padrao: %d)\n", HEIGHT);
    printf("  --block-x <N>         Threads por bloco em X (padrao: 16)\n");
    printf("  --block-y <N>         Threads por bloco em Y (padrao: 16)\n");
    printf("  --strategy <S>        Estrategia GPU: 2d (padrao) ou dynamic\n");
    printf("  --pinned              Usa memoria host page-locked (cudaMallocHost)\n");
    printf("  --pageable            Usa memoria host paginavel padrao (malloc)\n");
    printf("  --symmetry            Explora simetria axial quando aplicavel\n");
    printf("  --no-symmetry         Calcula todas as linhas (padrao)\n");
    printf("  --warmup <N>          Execucoes de aquecimento descartadas (padrao: 1)\n");
    printf("  --warp-stats          Calcula estatisticas de divergencia de warps e blocos\n");
    printf("  --no-io               Nao grava arquivos .bin e .ppm (util em benchmarks)\n");
    printf("  --help                Exibe esta ajuda\n");
}

int main(int argc, char *argv[]) {
    int width = WIDTH;
    int height = HEIGHT;
    int is_seahorse = 0;
    int use_symmetry = 0;
    int block_x = 16;
    int block_y = 16;
    int is_dynamic = 0;
    int use_pinned = 0;
    int warmup_runs = 1;
    int warp_stats = 0;
    int skip_io = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-s") == 0 || strcmp(argv[i], "--seahorse") == 0) {
            is_seahorse = 1;
        } else if (strcmp(argv[i], "-w") == 0 || strcmp(argv[i], "--width") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "A opcao %s exige um valor inteiro.\n", argv[i]);
                return EXIT_FAILURE;
            }
            width = atoi(argv[++i]);
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--height") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "A opcao %s exige um valor inteiro.\n", argv[i]);
                return EXIT_FAILURE;
            }
            height = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--block-x") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "A opcao --block-x exige um valor inteiro.\n");
                return EXIT_FAILURE;
            }
            block_x = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--block-y") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "A opcao --block-y exige um valor inteiro.\n");
                return EXIT_FAILURE;
            }
            block_y = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--strategy") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "A opcao --strategy exige '2d' ou 'dynamic'.\n");
                return EXIT_FAILURE;
            }
            const char *strat = argv[++i];
            if (strcmp(strat, "2d") == 0) {
                is_dynamic = 0;
            } else if (strcmp(strat, "dynamic") == 0) {
                is_dynamic = 1;
            } else {
                fprintf(stderr, "Estrategia invalida: %s. Use '2d' ou 'dynamic'.\n", strat);
                return EXIT_FAILURE;
            }
        } else if (strcmp(argv[i], "--pinned") == 0) {
            use_pinned = 1;
        } else if (strcmp(argv[i], "--pageable") == 0) {
            use_pinned = 0;
        } else if (strcmp(argv[i], "--symmetry") == 0) {
            use_symmetry = 1;
        } else if (strcmp(argv[i], "--no-symmetry") == 0) {
            use_symmetry = 0;
        } else if (strcmp(argv[i], "--warmup") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "A opcao --warmup exige um inteiro >= 0.\n");
                return EXIT_FAILURE;
            }
            warmup_runs = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--warp-stats") == 0) {
            warp_stats = 1;
        } else if (strcmp(argv[i], "--no-io") == 0) {
            skip_io = 1;
        } else if (strcmp(argv[i], "--help") == 0) {
            print_usage(argv[0]);
            return EXIT_SUCCESS;
        } else {
            fprintf(stderr, "Opcao desconhecida: %s\n", argv[i]);
            print_usage(argv[0]);
            return EXIT_FAILURE;
        }
    }

    if (width < 2 || height < 2) {
        fprintf(stderr, "Largura e altura devem ser maiores ou iguais a 2.\n");
        return EXIT_FAILURE;
    }
    if (block_x < 1 || block_y < 1) {
        fprintf(stderr, "As dimensoes do bloco devem ser positivas.\n");
        return EXIT_FAILURE;
    }
    if (warmup_runs < 0) {
        fprintf(stderr, "O numero de execucoes de warm-up deve ser >= 0.\n");
        return EXIT_FAILURE;
    }

    int device_count = 0;
    CUDA_CHECK(cudaGetDeviceCount(&device_count));
    if (device_count <= 0) {
        fprintf(stderr, "Nenhum dispositivo CUDA compativel encontrado.\n");
        return EXIT_FAILURE;
    }

    int device_id = 0;
    CUDA_CHECK(cudaSetDevice(device_id));
    cudaDeviceProp prop;
    CUDA_CHECK(cudaGetDeviceProperties(&prop, device_id));

    int threads_per_block = block_x * block_y;
    if (threads_per_block > prop.maxThreadsPerBlock ||
        block_x > prop.maxThreadsDim[0] || block_y > prop.maxThreadsDim[1]) {
        fprintf(stderr,
                "Configuracao de bloco %dx%d (%d threads) excede o limite do dispositivo (%d threads, max %dx%d).\n",
                block_x, block_y, threads_per_block, prop.maxThreadsPerBlock,
                prop.maxThreadsDim[0], prop.maxThreadsDim[1]);
        return EXIT_FAILURE;
    }

    double re_min, re_max, im_min, im_max, re_step, im_step;
    int max_iter;
    configure_view(width, height, is_seahorse, &re_min, &re_max, &im_min, &im_max,
                   &re_step, &im_step, &max_iter);

    int is_symmetric = 0;
    if (use_symmetry && im_max > 0.0 && (im_min + im_max) > -0.000001 &&
        (im_min + im_max) < 0.000001) {
        is_symmetric = 1;
    }
    int limit_y = is_symmetric ? ((height + 1) / 2) : height;

    MandelbrotParams h_params;
    h_params.re_min = re_min;
    h_params.im_min = im_min;
    h_params.re_step = re_step;
    h_params.im_step = im_step;
    h_params.width = width;
    h_params.height = height;
    h_params.limit_y = limit_y;
    h_params.max_iter = max_iter;
    h_params.is_symmetric = is_symmetric;

    int tiles_x = (width + block_x - 1) / block_x;
    int tiles_y = (limit_y + block_y - 1) / block_y;
    int total_tiles = tiles_x * tiles_y;

    if (tiles_x > prop.maxGridSize[0] || tiles_y > prop.maxGridSize[1]) {
        fprintf(stderr, "Grade %dx%d excede o limite da GPU (%dx%d).\n",
                tiles_x, tiles_y, prop.maxGridSize[0], prop.maxGridSize[1]);
        return EXIT_FAILURE;
    }

    dim3 block_dim(block_x, block_y);
    dim3 grid_dim;

    int active_blocks_per_sm = 0;
    if (!is_dynamic) {
        grid_dim = dim3(tiles_x, tiles_y);
        CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(
            &active_blocks_per_sm, mandelbrot_kernel_2d, threads_per_block, 0));
    } else {
        CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(
            &active_blocks_per_sm, mandelbrot_kernel_dynamic, threads_per_block, 0));
        int persistent_blocks = prop.multiProcessorCount * active_blocks_per_sm;
        if (persistent_blocks < 1) {
            persistent_blocks = prop.multiProcessorCount;
        }
        if (persistent_blocks > total_tiles) {
            persistent_blocks = total_tiles;
        }
        grid_dim = dim3(persistent_blocks, 1);
    }

    double theoretical_occupancy = 0.0;
    if (prop.maxThreadsPerMultiProcessor > 0) {
        theoretical_occupancy =
            (double)(active_blocks_per_sm * threads_per_block) /
            (double)prop.maxThreadsPerMultiProcessor * 100.0;
    }

    size_t matrix_bytes = (size_t)width * (size_t)height * sizeof(int32_t);
    int32_t *h_iterations = NULL;
    if (use_pinned) {
        CUDA_CHECK(cudaMallocHost((void **)&h_iterations, matrix_bytes));
    } else {
        h_iterations = createMatrix(width, height);
        if (!h_iterations) {
            return EXIT_FAILURE;
        }
    }

    int32_t *d_iterations = NULL;
    int *d_next_tile = NULL;
    CUDA_CHECK(cudaMalloc((void **)&d_iterations, matrix_bytes));
    if (is_dynamic) {
        CUDA_CHECK(cudaMalloc((void **)&d_next_tile, sizeof(int)));
    }

    /* Warm-up descartado: elimina custo de inicializacao de contexto e caches frias. */
    for (int w = 0; w < warmup_runs; w++) {
        CUDA_CHECK(cudaMemcpyToSymbol(d_params, &h_params, sizeof(MandelbrotParams)));
        if (!is_dynamic) {
            mandelbrot_kernel_2d<<<grid_dim, block_dim>>>(d_iterations);
        } else {
            CUDA_CHECK(cudaMemset(d_next_tile, 0, sizeof(int)));
            mandelbrot_kernel_dynamic<<<grid_dim, block_dim>>>(
                d_iterations, d_next_tile, tiles_x, total_tiles);
        }
        CUDA_CHECK(cudaGetLastError());
        CUDA_CHECK(cudaMemcpy(h_iterations, d_iterations, matrix_bytes, cudaMemcpyDeviceToHost));
        CUDA_CHECK(cudaDeviceSynchronize());
    }

    cudaEvent_t ev_start, ev_h2d_end, ev_kernel_end, ev_d2h_end;
    CUDA_CHECK(cudaEventCreate(&ev_start));
    CUDA_CHECK(cudaEventCreate(&ev_h2d_end));
    CUDA_CHECK(cudaEventCreate(&ev_kernel_end));
    CUDA_CHECK(cudaEventCreate(&ev_d2h_end));

    CUDA_CHECK(cudaEventRecord(ev_start, 0));
    CUDA_CHECK(cudaMemcpyToSymbol(d_params, &h_params, sizeof(MandelbrotParams)));
    if (is_dynamic) {
        CUDA_CHECK(cudaMemset(d_next_tile, 0, sizeof(int)));
    }
    CUDA_CHECK(cudaEventRecord(ev_h2d_end, 0));

    if (!is_dynamic) {
        mandelbrot_kernel_2d<<<grid_dim, block_dim>>>(d_iterations);
    } else {
        mandelbrot_kernel_dynamic<<<grid_dim, block_dim>>>(
            d_iterations, d_next_tile, tiles_x, total_tiles);
    }
    CUDA_CHECK(cudaGetLastError());
    CUDA_CHECK(cudaEventRecord(ev_kernel_end, 0));

    CUDA_CHECK(cudaMemcpy(h_iterations, d_iterations, matrix_bytes, cudaMemcpyDeviceToHost));
    CUDA_CHECK(cudaEventRecord(ev_d2h_end, 0));
    CUDA_CHECK(cudaEventSynchronize(ev_d2h_end));

    float ms_h2d = 0.0f, ms_kernel = 0.0f, ms_d2h = 0.0f, ms_total = 0.0f;
    CUDA_CHECK(cudaEventElapsedTime(&ms_h2d, ev_start, ev_h2d_end));
    CUDA_CHECK(cudaEventElapsedTime(&ms_kernel, ev_h2d_end, ev_kernel_end));
    CUDA_CHECK(cudaEventElapsedTime(&ms_d2h, ev_kernel_end, ev_d2h_end));
    CUDA_CHECK(cudaEventElapsedTime(&ms_total, ev_start, ev_d2h_end));

    double t_h2d = (double)ms_h2d * 1e-3;
    double t_kernel = (double)ms_kernel * 1e-3;
    double t_d2h = (double)ms_d2h * 1e-3;
    double t_gpu_total = (double)ms_total * 1e-3;
    double d2h_bandwidth_gbs = (t_d2h > 0.0) ? ((double)matrix_bytes / (t_d2h * 1e9)) : 0.0;
    double transfer_pct = (t_gpu_total > 0.0) ? (((t_h2d + t_d2h) / t_gpu_total) * 100.0) : 0.0;

    printf("=== RESUMO DA EXECUCAO (CUDA) ===\n");
    printf("Dispositivo GPU: %s (sm_%d%d, %d SMs, %.0f MiB VRAM)\n",
           prop.name, prop.major, prop.minor, prop.multiProcessorCount,
           (double)prop.totalGlobalMem / (1024.0 * 1024.0));
    printf("Modo: %s\n", is_seahorse ? "Vale dos Cavalos-Marinhos (Estresse)" : "Padrao (Vista Completa)");
    printf("Resolucao: %dx%d\n", width, height);
    printf("Max iteracoes: %d\n", max_iter);
    printf("Simetria explorada: %s\n", is_symmetric ? "Sim" : "Nao");
    printf("Estrategia: %s\n", is_dynamic ? "dynamic" : "2d");
    printf("Memoria host: %s\n", use_pinned ? "pinned" : "pageable");
    printf("Configuracao de grade/bloco: bloco %dx%d (%d threads), grade %ux%u (%lu blocos)\n",
           block_x, block_y, threads_per_block, grid_dim.x, grid_dim.y,
           (unsigned long)grid_dim.x * (unsigned long)grid_dim.y);
    if (is_dynamic) {
        printf("Tiles totais na fila dinamica: %d (%dx%d)\n", total_tiles, tiles_x, tiles_y);
    }
    printf("Blocos ativos teoricos por SM: %d (ocupacao teorica: %.2f%%)\n",
           active_blocks_per_sm, theoretical_occupancy);
    printf("Warm-up (descartado): %d execucao(oes)\n", warmup_runs);
    printf("Tempo H->D (constante/controle): %.6f segundos\n", t_h2d);
    printf("Tempo de Kernel (T_kernel): %.6f segundos\n", t_kernel);
    printf("Tempo D->H (copia matriz): %.6f segundos\n", t_d2h);
    printf("Tempo Total GPU (T_gpu): %.6f segundos\n", t_gpu_total);
    printf("Vazao D->H: %.2f GB/s\n", d2h_bandwidth_gbs);
    printf("Parcela de transferencia: %.2f%% do T_gpu\n", transfer_pct);

    if (warp_stats) {
        compute_warp_and_block_stats(h_iterations, &h_params, block_x, block_y, prop.warpSize);
    }

    if (!skip_io) {
        double t_io_start = wall_time_seconds();
        save_bin("mandelbrot_cuda.bin", h_iterations, width, height);
        save_ppm("mandelbrot_cuda.ppm", h_iterations, width, height, max_iter);
        double t_io = wall_time_seconds() - t_io_start;
        printf("Tempo de E/S: %.6f segundos\n", t_io);
    }

    CUDA_CHECK(cudaEventDestroy(ev_start));
    CUDA_CHECK(cudaEventDestroy(ev_h2d_end));
    CUDA_CHECK(cudaEventDestroy(ev_kernel_end));
    CUDA_CHECK(cudaEventDestroy(ev_d2h_end));

    if (d_next_tile) {
        CUDA_CHECK(cudaFree(d_next_tile));
    }
    CUDA_CHECK(cudaFree(d_iterations));

    if (use_pinned) {
        CUDA_CHECK(cudaFreeHost(h_iterations));
    } else {
        free(h_iterations);
    }

    return EXIT_SUCCESS;
}
