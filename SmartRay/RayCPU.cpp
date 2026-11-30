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

// The Qwen3-VL Instruct model is decoded only on CPU. No Metal offload.
char *ray_cpu_generate(const char *model_path, const char *projector, const char *prompt,
                       const uint8_t *jpeg, size_t jpeg_len, int max_tokens,
                       int threads, void *flag, int *status) {
    if (!status) return nullptr;
    *status = 1;
    if (!model_path || !prompt || cancelled(flag)) return nullptr;
    try {
        ray_cpu_initialize();
        auto mp = llama_model_default_params();
        ggml_backend_dev_t cpu_only[] = {nullptr};
        mp.devices = cpu_only;
        mp.n_gpu_layers = 0;
        mp.progress_callback = loading;
        mp.progress_callback_user_data = flag;
        std::unique_ptr<llama_model, decltype(&llama_model_free)> model(
            llama_model_load_from_file(model_path, mp), llama_model_free);
        if (!model) return nullptr;
        auto cp = llama_context_default_params();
        cp.n_ctx = 4096;
        cp.n_batch = 128;
        cp.n_ubatch = 128;
        cp.n_threads = std::clamp(threads, 1, 4);
        cp.n_threads_batch = cp.n_threads;
        cp.offload_kqv = false;
        cp.op_offload = false;
        cp.abort_callback = cancelled;
        cp.abort_callback_data = flag;
        std::unique_ptr<llama_context, decltype(&llama_free)> ctx(
            llama_init_from_model(model.get(), cp), llama_free);
        if (!ctx) { *status = 2; return nullptr; }
        const auto *vocab = llama_model_get_vocab(model.get());
        std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> batch(
            llama_batch_ext_init(ctx.get()), llama_batch_ext_free);
        if (!batch) { *status = 2; return nullptr; }
        llama_pos past = 0;
        const int output_limit = std::clamp(max_tokens, 1, 384);
        if (jpeg && jpeg_len > 0) {
            auto vp = mtmd_context_params_default();
            vp.use_gpu = false;
            vp.n_threads = cp.n_threads;
            vp.warmup = false;
            vp.image_max_tokens = 384;
            vp.progress_callback = loading;
            vp.progress_callback_user_data = flag;
            std::unique_ptr<mtmd_context, decltype(&mtmd_free)> vision(
                mtmd_init_from_file(projector, model.get(), vp), mtmd_free);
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
            if (n > 0) out.append(piece, n);
            if (past >= (llama_pos)llama_n_ctx(ctx.get()) - 1) break;
            llama_batch_ext_clear(batch.get());
            int index = llama_batch_ext_add_token(batch.get(), 0, token);
            if (index < 0 || !llama_batch_ext_set_pos(batch.get(), index, &past)) { *status = 12; return nullptr; }
            llama_batch_ext_set_output_logits(batch.get(), index, true);
            ++past;
            if (llama_process(ctx.get(), LLAMA_PROCESS_TYPE_DECODE, batch.get()) != 0) { *status = cancelled(flag) ? 6 : 13; return nullptr; }
        }
        if (cancelled(flag)) { *status = 6; return nullptr; }
        *status = 0;
        return strdup(out.c_str());
    } catch (...) { *status = 7; return nullptr; }
}
