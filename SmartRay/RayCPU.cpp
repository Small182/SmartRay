#include "RayCPU.h"
#include <llama/llama.h>
#include <llama/mtmd.h>
#include <llama/mtmd-helper.h>
#include <atomic>
#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

static std::once_flag backend_once;
void ray_cpu_initialize(void) { std::call_once(backend_once, [] { llama_backend_init(); }); }
void *ray_cpu_cancel_new(void) { return new std::atomic_bool(false); }
void ray_cpu_cancel_set(void *flag) { if (flag) static_cast<std::atomic_bool *>(flag)->store(true); }
void ray_cpu_cancel_free(void *flag) { delete static_cast<std::atomic_bool *>(flag); }
void ray_cpu_string_free(char *text) { std::free(text); }
static bool cancelled(void *flag) { return flag && static_cast<std::atomic_bool *>(flag)->load(); }
static bool loading(float, void *flag) { return !cancelled(flag); }

// A single cached model, protected by a mutex. Contexts remain per request.
static std::mutex model_mutex;
static std::unique_ptr<llama_model, decltype(&llama_model_free)> cached_model(nullptr, llama_model_free);
static std::string cached_path;
static bool cached_gpu = false;
int ray_cpu_gpu_available(void) { ray_cpu_initialize(); return llama_supports_gpu_offload() ? 1 : 0; }
void ray_cpu_release(int gpu_only) {
    std::lock_guard<std::mutex> lock(model_mutex);
    if (!gpu_only || cached_gpu) { cached_model.reset(); cached_path.clear(); cached_gpu = false; }
}

char *ray_cpu_generate(const char *model_path, const char *projector, const char *prompt,
                       const uint8_t *jpeg, size_t jpeg_len, int max_tokens,
                       int threads, int gpu, void *flag, int *status,
                       void (*progress)(const char *, size_t, void *), void *progress_data) {
    if (!status) return nullptr;
    *status = 1;
    if (!model_path || !prompt || cancelled(flag)) return nullptr;
    try {
        ray_cpu_initialize();
        std::lock_guard<std::mutex> lock(model_mutex);
        if (cancelled(flag)) { *status = 6; return nullptr; }
        const bool use_gpu = gpu != 0 && llama_supports_gpu_offload();
        if (!cached_model || cached_path != model_path || cached_gpu != use_gpu) {
            cached_model.reset(); cached_path.clear(); cached_gpu = false;
            auto mp = llama_model_default_params();
            ggml_backend_dev_t cpu_only[] = {nullptr};
            if (!use_gpu) mp.devices = cpu_only;
            mp.n_gpu_layers = use_gpu ? -1 : 0;
            mp.progress_callback = loading;
            mp.progress_callback_user_data = flag;
            cached_model.reset(llama_model_load_from_file(model_path, mp));
            if (!cached_model) { *status = cancelled(flag) ? 6 : 1; return nullptr; }
            cached_path = model_path;
            cached_gpu = use_gpu;
        }
        auto *model = cached_model.get();
        auto cp = llama_context_default_params();
        cp.n_ctx = 4096;
        cp.n_batch = 128;
        cp.n_ubatch = 128;
        cp.n_threads = std::clamp(threads, 1, 4);
        cp.n_threads_batch = cp.n_threads;
        cp.offload_kqv = use_gpu;
        cp.op_offload = use_gpu;
        cp.abort_callback = cancelled;
        cp.abort_callback_data = flag;
        std::unique_ptr<llama_context, decltype(&llama_free)> ctx(
            llama_init_from_model(model, cp), llama_free);
        if (!ctx) { *status = 2; return nullptr; }
        const auto *vocab = llama_model_get_vocab(model);
        std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> batch(
            llama_batch_ext_init(ctx.get()), llama_batch_ext_free);
        if (!batch) { *status = 2; return nullptr; }
        llama_pos past = 0;
        const int output_limit = std::clamp(max_tokens, 1, 384);
        if (jpeg && jpeg_len > 0) {
            auto vp = mtmd_context_params_default();
            vp.use_gpu = use_gpu;
            vp.n_threads = cp.n_threads;
            vp.warmup = false;
            vp.image_max_tokens = use_gpu ? 1024 : 640;
            vp.progress_callback = loading;
            vp.progress_callback_user_data = flag;
            std::unique_ptr<mtmd_context, decltype(&mtmd_free)> vision(
                mtmd_init_from_file(projector, model, vp), mtmd_free);
            if (!vision || !mtmd_support_vision(vision.get())) { *status = 3; return nullptr; }
            auto decoded = mtmd_helper_bitmap_init_from_buf(vision.get(), jpeg, jpeg_len, false, mtmd_helper_init_opt_default());
            std::unique_ptr<mtmd_bitmap, decltype(&mtmd_bitmap_free)> bitmap(decoded.bitmap, mtmd_bitmap_free);
            if (!bitmap) { *status = 3; return nullptr; }
            std::unique_ptr<mtmd_input_chunks, decltype(&mtmd_input_chunks_free)> chunks(mtmd_input_chunks_init(), mtmd_input_chunks_free);
            const mtmd_bitmap *images[] = {bitmap.get()};
            mtmd_input_text text = {prompt, std::strlen(prompt), true, true};
            if (!chunks || mtmd_tokenize(vision.get(), chunks.get(), &text, images, 1) != 0) { *status = 3; return nullptr; }
            if (mtmd_helper_get_n_tokens(chunks.get()) + output_limit >= llama_n_ctx(ctx.get())) { *status = 4; return nullptr; }
            if (cancelled(flag)) { *status = 6; return nullptr; }
            if (mtmd_helper_eval_chunks(vision.get(), ctx.get(), chunks.get(), 0, 0, cp.n_batch, true, &past) != 0) { *status = cancelled(flag) ? 6 : 14; return nullptr; }
        } else {
            std::vector<llama_token> tokens(std::strlen(prompt) + 32);
            int n = llama_tokenize(vocab, prompt, (int)std::strlen(prompt), tokens.data(), (int)tokens.size(), true, true);
            if (n <= 0 || n + output_limit >= (int)llama_n_ctx(ctx.get())) { *status = 4; return nullptr; }
            for (int i = 0; i < n;) {
                llama_batch_ext_clear(batch.get());
                int index = -1;
                for (int k = 0; k < (int)cp.n_batch && i < n; k++, i++) {
                    index = llama_batch_ext_add_token(batch.get(), 0, tokens[i]);
                    if (index < 0 || !llama_batch_ext_set_pos(batch.get(), index, &past)) { *status = 10; return nullptr; }
                    past++;
                }
                if (i == n) llama_batch_ext_set_output_logits(batch.get(), index, true);
                if (cancelled(flag)) { *status = 6; return nullptr; }
                if (llama_process(ctx.get(), LLAMA_PROCESS_TYPE_DECODE, batch.get()) != 0) { *status = cancelled(flag) ? 6 : 11; return nullptr; }
            }
        }
        std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(llama_sampler_init_greedy(), llama_sampler_free);
        if (!sampler) { *status = 5; return nullptr; }
        std::string out;
        for (int i = 0; i < output_limit && !cancelled(flag); ++i) {
            llama_token token = llama_sampler_sample(sampler.get(), ctx.get(), -1);
            if (llama_vocab_is_eog(vocab, token)) break;
            char piece[1024];
            int n = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, false);
            if (n > 0) {
                out.append(piece, n);
                if (progress && (i % 4 == 0 || std::memchr(piece, '.', n) || std::memchr(piece, '?', n) || std::memchr(piece, '!', n))) progress(out.data(), out.size(), progress_data);
            }
            if (past >= (llama_pos)llama_n_ctx(ctx.get()) - 1) break;
            llama_batch_ext_clear(batch.get());
            int index = llama_batch_ext_add_token(batch.get(), 0, token);
            if (index < 0 || !llama_batch_ext_set_pos(batch.get(), index, &past)) { *status = 12; return nullptr; }
            llama_batch_ext_set_output_logits(batch.get(), index, true);
            ++past;
            if (llama_process(ctx.get(), LLAMA_PROCESS_TYPE_DECODE, batch.get()) != 0) { *status = cancelled(flag) ? 6 : 13; return nullptr; }
        }
        if (cancelled(flag)) { *status = 6; return nullptr; }
        if (progress && !out.empty()) progress(out.data(), out.size(), progress_data);
        *status = 0;
        return strdup(out.c_str());
    } catch (...) { *status = 7; return nullptr; }
}
