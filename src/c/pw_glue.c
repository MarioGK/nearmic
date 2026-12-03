#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "pw_glue.h"

#include <dlfcn.h>
#include <errno.h>
#include <linux/futex.h>
#include <spa/param/audio/format-utils.h>
#include <spa/param/audio/raw.h>
#include <pipewire/pipewire.h>
#include <pipewire/thread-loop.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define RING 16384
#define RING_MASK (RING - 1)
/* Latency modes. The out ring is the queue between the DSP worker and the
   playback callback, so whatever it holds is added latency on the microphone
   the host sees. A mode pairs the PipeWire cycle (node.latency: what the
   graph is asked to move per cycle) with a ring reserve, and the reserve
   stays 256 samples (5.3 ms) above one cycle's read: that gap is the slack
   the worker has when a cycle arrives. normal is the original setting
   (512-sample cycle, 16 ms of reserve); low halves both. A 480-sample engine
   delivers in 10 ms bursts, so the level swings by about one burst around
   the reserve. */
/* Single ultra-low-latency streaming mode: 128-sample (2.67 ms) PipeWire cycle
   and 288-sample (6.00 ms) output ring reserve. Combined with deepfilter-ll
   (480 samples = 10.0 ms) and the 48-sample (1.0 ms) smooth look-ahead limiter,
   total NearMic latency is 19.7 ms (<20 ms). */
#define CYCLE_NORMAL 128
#define CYCLE_LOW 128
#define RESERVE_NORMAL 288
#define RESERVE_LOW 288

static const char *cycle_string(int low) { (void)low; return "128/48000"; }

struct Api {
    void (*pw_init)(int *, char ***);
    void (*pw_deinit)(void);
    struct pw_thread_loop *(*pw_thread_loop_new)(const char *, const struct spa_dict *);
    void (*pw_thread_loop_destroy)(struct pw_thread_loop *);
    struct pw_loop *(*pw_thread_loop_get_loop)(struct pw_thread_loop *);
    int (*pw_thread_loop_start)(struct pw_thread_loop *);
    void (*pw_thread_loop_stop)(struct pw_thread_loop *);
    void (*pw_thread_loop_lock)(struct pw_thread_loop *);
    void (*pw_thread_loop_unlock)(struct pw_thread_loop *);
    struct pw_context *(*pw_context_new)(struct pw_loop *, struct pw_properties *, size_t);
    void (*pw_context_destroy)(struct pw_context *);
    struct pw_core *(*pw_context_connect)(struct pw_context *, struct pw_properties *, size_t);
    int (*pw_core_disconnect)(struct pw_core *);
    struct pw_properties *(*pw_properties_new)(const char *, ...);
    int (*pw_properties_set)(struct pw_properties *, const char *, const char *);
    void (*pw_properties_free)(struct pw_properties *);
    struct pw_stream *(*pw_stream_new)(struct pw_core *, const char *, struct pw_properties *);
    void (*pw_stream_add_listener)(struct pw_stream *, struct spa_hook *, const struct pw_stream_events *, void *);
    int (*pw_stream_connect)(struct pw_stream *, enum pw_direction, uint32_t, enum pw_stream_flags, const struct spa_pod **, uint32_t);
    void (*pw_stream_destroy)(struct pw_stream *);
    int (*pw_stream_update_params)(struct pw_stream *, const struct spa_pod **, uint32_t);
    struct pw_buffer *(*pw_stream_dequeue_buffer)(struct pw_stream *);
    int (*pw_stream_queue_buffer)(struct pw_stream *, struct pw_buffer *);
    int (*pw_stream_set_active)(struct pw_stream *, bool);
    uint32_t (*pw_stream_get_node_id)(struct pw_stream *);
    int (*pw_stream_update_properties)(struct pw_stream *, const struct spa_dict *);
    /* Optional: missing before PipeWire 0.3.50, when latency is not reported. */
    int (*pw_stream_get_time_n)(struct pw_stream *, struct pw_time *, size_t);
};

static struct Api api;
static void *lib;
static char errbuf[256];
static struct pw_thread_loop *loop;
static struct pw_context *context;
static struct pw_core *core;
static struct pw_stream *capture;
static struct pw_stream *source;
static struct pw_stream *listen;
static struct spa_hook core_listener;
static struct spa_hook capture_listener;
static struct spa_hook source_listener;
static struct spa_hook listen_listener;
static atomic_int core_disconnected;
static atomic_uint wake_seq;
static atomic_int worker_waiting;
static atomic_uint source_live;
static atomic_uint capture_live;
static atomic_int capture_error;
static atomic_ullong capture_total;
static atomic_ullong underrun_count;
static atomic_uint max_request;
static atomic_ullong missing_total;
static atomic_uint refill_request;
static atomic_ullong in_total;
static atomic_ullong out_total;
static atomic_ullong served_total;
static atomic_ullong played_total;
static atomic_uint node_id;
static atomic_int listen_wanted;
static atomic_uint listen_live;
static atomic_uint last_request;
/* The ring level a consumer found at its last read, and how many reads
   happened. The worker's servo keys on this. */
static atomic_uint served_level;
static atomic_uint served_reads;
/* Latency mode: what the daemon wants, what the open streams were given, and
   the reserve the worker holds in the output rings (samples). */
static atomic_int low_wanted;
static atomic_int low_applied;
static atomic_uint reserve_target = RESERVE_NORMAL;
/* Silence written into the out ring when the streams were opened. The source
   path may not read past what was ever written, so this is part of that sum. */
static atomic_ullong out_prefill;

struct Ring {
    float samples[RING];
    atomic_uint r;
    atomic_uint w;
};

static struct Ring in_ring;
static struct Ring out_ring;
static struct Ring listen_ring;

static uint32_t ring_count(struct Ring *ring) {
    uint32_t w = atomic_load_explicit(&ring->w, memory_order_acquire);
    uint32_t r = atomic_load_explicit(&ring->r, memory_order_relaxed);
    return (w - r) & RING_MASK;
}

static uint32_t ring_write(struct Ring *ring, const float *src, uint32_t n) {
    uint32_t w = atomic_load_explicit(&ring->w, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&ring->r, memory_order_acquire);
    uint32_t used = (w - r) & RING_MASK;
    uint32_t space = RING_MASK - used;
    if (n > space) n = space;
    for (uint32_t i = 0; i < n; i++) ring->samples[(w + i) & RING_MASK] = src[i];
    atomic_store_explicit(&ring->w, (w + n) & RING_MASK, memory_order_release);
    return n;
}

static uint32_t ring_read(struct Ring *ring, float *dst, uint32_t n) {
    uint32_t r = atomic_load_explicit(&ring->r, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ring->w, memory_order_acquire);
    uint32_t have = (w - r) & RING_MASK;
    if (n > have) n = have;
    for (uint32_t i = 0; i < n; i++) dst[i] = ring->samples[(r + i) & RING_MASK];
    atomic_store_explicit(&ring->r, (r + n) & RING_MASK, memory_order_release);
    return n;
}

static int load_api(void) {
    const char *names[] = {"libpipewire-0.3.so.0", "libpipewire-0.3.so.2", "libpipewire-0.3.so", NULL};
    const char *tried = names[0];
    for (int i = 0; names[i]; i++) {
        tried = names[i];
        lib = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
        if (lib) break;
    }
    if (!lib) {
        snprintf(errbuf, sizeof errbuf, "%s: %s", tried, dlerror());
        return -1;
    }
#define LOAD(name)                                                                 \
    do {                                                                           \
        api.name = dlsym(lib, #name);                                             \
        if (!api.name) {                                                           \
            snprintf(errbuf, sizeof errbuf, "missing symbol %s", #name);          \
            return -1;                                                             \
        }                                                                          \
    } while (0)
    LOAD(pw_init);
    LOAD(pw_deinit);
    LOAD(pw_thread_loop_new);
    LOAD(pw_thread_loop_destroy);
    LOAD(pw_thread_loop_get_loop);
    LOAD(pw_thread_loop_start);
    LOAD(pw_thread_loop_stop);
    LOAD(pw_thread_loop_lock);
    LOAD(pw_thread_loop_unlock);
    LOAD(pw_context_new);
    LOAD(pw_context_destroy);
    LOAD(pw_context_connect);
    LOAD(pw_core_disconnect);
    LOAD(pw_properties_new);
    LOAD(pw_properties_set);
    LOAD(pw_properties_free);
    LOAD(pw_stream_new);
    LOAD(pw_stream_add_listener);
    LOAD(pw_stream_connect);
    LOAD(pw_stream_destroy);
    LOAD(pw_stream_update_params);
    LOAD(pw_stream_dequeue_buffer);
    LOAD(pw_stream_queue_buffer);
    LOAD(pw_stream_set_active);
    LOAD(pw_stream_get_node_id);
    LOAD(pw_stream_update_properties);
#undef LOAD
    api.pw_stream_get_time_n = dlsym(lib, "pw_stream_get_time_n");
    return 0;
}

static const struct spa_pod *audio_format(struct spa_pod_builder *b) {
    struct spa_audio_info_raw info = SPA_AUDIO_INFO_RAW_INIT(
        .format = SPA_AUDIO_FORMAT_F32,
        .rate = 48000,
        .channels = 1,
        .position = {SPA_AUDIO_CHANNEL_MONO});
    return spa_format_audio_raw_build(b, SPA_PARAM_EnumFormat, &info);
}

static void negotiate(struct pw_stream *stream, uint32_t id, const struct spa_pod *param) {
    if (id != SPA_PARAM_Format || param == NULL) return;
    struct spa_audio_info_raw info;
    if (spa_format_audio_raw_parse(param, &info) < 0) return;
    uint8_t buffer[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    const struct spa_pod *params[1];
    int stride = (int)(sizeof(float) * (info.channels ? info.channels : 1));
    /* The graph quantum moves. A buffer smaller than the quantum makes every
       cycle look like an underrun and holds the last sample. */
    int min_size = 64 * stride;
    int def_size = 2048 * stride;
    int max_size = 8192 * stride;
    params[0] = spa_pod_builder_add_object(&b,
        SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(8, 2, 32),
        SPA_PARAM_BUFFERS_size, SPA_POD_CHOICE_RANGE_Int(def_size, min_size, max_size),
        SPA_PARAM_BUFFERS_stride, SPA_POD_Int(stride));
    api.pw_stream_update_params(stream, params, 1);
}

static void on_capture_param(void *data, uint32_t id, const struct spa_pod *param) {
    (void)data;
    negotiate(capture, id, param);
}

static void on_source_param(void *data, uint32_t id, const struct spa_pod *param) {
    (void)data;
    negotiate(source, id, param);
}

static void on_listen_param(void *data, uint32_t id, const struct spa_pod *param) {
    (void)data;
    negotiate(listen, id, param);
}

static inline void wake_worker(void) {
    atomic_fetch_add_explicit(&wake_seq, 1, memory_order_release);
    if (atomic_load_explicit(&worker_waiting, memory_order_acquire)) {
        syscall(SYS_futex, &wake_seq, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0);
    }
}

void nm_pw_wait(uint32_t timeout_ms) {
    uint32_t seq = atomic_load_explicit(&wake_seq, memory_order_acquire);
    atomic_store_explicit(&worker_waiting, 1, memory_order_release);
    if (atomic_load_explicit(&wake_seq, memory_order_acquire) == seq) {
        struct timespec ts;
        ts.tv_sec = timeout_ms / 1000;
        ts.tv_nsec = (long)(timeout_ms % 1000) * 1000000L;
        syscall(SYS_futex, &wake_seq, FUTEX_WAIT_PRIVATE, seq, &ts, NULL, 0);
    }
    atomic_store_explicit(&worker_waiting, 0, memory_order_relaxed);
}

void nm_pw_wake(void) { wake_worker(); }

static void on_capture_process(void *data) {
    (void)data;
    struct pw_buffer *b = api.pw_stream_dequeue_buffer(capture);
    if (!b) return;
    struct spa_data *d = &b->buffer->datas[0];
    if (d->data && d->chunk && d->chunk->size) {
        uint32_t n = d->chunk->size / (uint32_t)sizeof(float);
        const float *src = SPA_PTROFF(d->data, d->chunk->offset, float);
        ring_write(&in_ring, src, n);
        atomic_fetch_add_explicit(&capture_total, n, memory_order_relaxed);
        wake_worker();
    }
    api.pw_stream_queue_buffer(capture, b);
}

static void fill_output(struct pw_stream *stream, struct Ring *ring, int count_underrun) {
    struct pw_buffer *b = api.pw_stream_dequeue_buffer(stream);
    if (!b) return;
    struct spa_data *d = &b->buffer->datas[0];
    float *dst = d->data;
    if (!dst || !d->chunk) {
        api.pw_stream_queue_buffer(stream, b);
        return;
    }
    uint32_t max = d->maxsize / (uint32_t)sizeof(float);
    uint32_t n = b->requested ? (uint32_t)b->requested : max;
    if (n > max) n = max;
    if (n == 0) n = max;
    if (n > atomic_load_explicit(&max_request, memory_order_relaxed)) {
        atomic_store_explicit(&max_request, n, memory_order_relaxed);
    }
    if (count_underrun) {
        atomic_store_explicit(&last_request, n, memory_order_relaxed);
        atomic_fetch_add_explicit(&played_total, n, memory_order_relaxed);
    }
    uint32_t got;
    /* Sampling the ring from the worker thread lands either side of this
       read, a whole cycle off one way or the other. This is the level the
       consumer actually gets. */
    if (count_underrun || !atomic_load_explicit(&source_live, memory_order_acquire)) {
        atomic_store_explicit(&served_level, ring_count(ring), memory_order_relaxed);
        atomic_fetch_add_explicit(&served_reads, 1, memory_order_relaxed);
    }
    if (!count_underrun) {
        /* Listen path: one consumer, drains the ring directly. */
        got = ring_read(ring, dst, n);
    } else {
        /* Source path: fan out to every consumer. The ring is a single
           timeline, so it may only advance as far as the worker has
           produced (out_total plus the startup prefill). A consumer that
           asks past that frontier - a second app on the same cycle, or a
           buffer with no requested size - gets the tail sample repeated
           instead of draining the reserve and starving every other
           consumer behind it. Only an empty ring below the frontier is a
           true producer stall and counts as an underrun. */
        uint64_t produced = atomic_load_explicit(&out_total, memory_order_acquire) +
            atomic_load_explicit(&out_prefill, memory_order_relaxed);
        uint64_t served = atomic_load_explicit(&served_total, memory_order_relaxed);
        uint64_t room = produced > served ? produced - served : 0;
        uint32_t take = room < n ? (uint32_t)room : n;
        got = ring_read(ring, dst, take);
        atomic_fetch_add_explicit(&served_total, got, memory_order_relaxed);
        if (got < take) {
            atomic_fetch_add_explicit(&underrun_count, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&missing_total, n - got, memory_order_relaxed);
            /* Ask the single ring writer (the DSP worker) to restore a small
               jitter reserve. Writing here would make the ring multi-producer. */
            atomic_store_explicit(&refill_request,
                atomic_load_explicit(&reserve_target, memory_order_relaxed), memory_order_release);
        }
    }
    if (got < n) {
        float last = got ? dst[got - 1] : 0.0f;
        uint32_t missing = n - got;
        uint32_t fade = missing < 32 ? missing : 32;
        for (uint32_t i = 0; i < fade; i++) {
            float gain = (float)(fade - 1 - i) / (float)fade;
            dst[got + i] = last * gain;
        }
        for (uint32_t i = got + fade; i < n; i++) dst[i] = 0.0f;
    }
    d->chunk->offset = 0;
    d->chunk->stride = (int)sizeof(float);
    d->chunk->size = n * (uint32_t)sizeof(float);
    b->size = n;
    api.pw_stream_queue_buffer(stream, b);
}

static void on_source_process(void *data) {
    (void)data;
    fill_output(source, &out_ring, 1);
}

static void on_listen_process(void *data) {
    (void)data;
    fill_output(listen, &listen_ring, 0);
}

/* The microphone is captured while an app records the source or while the
   monitor listens. Call with the thread loop locked. */
static void sync_capture_active(void) {
    int live = atomic_load_explicit(&source_live, memory_order_acquire) || listen_wanted;
    if (capture) api.pw_stream_set_active(capture, live);
}

static void on_capture_state(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    (void)data;
    (void)old;
    if (state == PW_STREAM_STATE_ERROR) {
        if (error) snprintf(errbuf, sizeof errbuf, "%s", error);
        atomic_store_explicit(&capture_error, 1, memory_order_release);
    }
    atomic_store_explicit(&capture_live, state == PW_STREAM_STATE_STREAMING ? 1u : 0u, memory_order_release);
    wake_worker();
}

static void on_source_state(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    (void)data;
    (void)old;
    if (state == PW_STREAM_STATE_ERROR) {
        if (error) snprintf(errbuf, sizeof errbuf, "%s", error);
        atomic_store_explicit(&core_disconnected, 1, memory_order_release);
    }
    int live = state == PW_STREAM_STATE_STREAMING;
    atomic_store_explicit(&source_live, live ? 1u : 0u, memory_order_release);
    sync_capture_active();
    wake_worker();
    uint32_t id = api.pw_stream_get_node_id(source);
    atomic_store_explicit(&node_id, id == PW_ID_ANY ? 0 : id, memory_order_release);
}

static void on_listen_state(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    (void)data;
    (void)old;
    if (error && state == PW_STREAM_STATE_ERROR) snprintf(errbuf, sizeof errbuf, "%s", error);
    atomic_store_explicit(&listen_live, state == PW_STREAM_STATE_STREAMING ? 1u : 0u, memory_order_release);
    wake_worker();
}

static void on_core_error(void *data, uint32_t id, int seq, int res, const char *message) {
    (void)data;
    (void)seq;
    if (id == PW_ID_CORE && (res == -EPIPE || res == -ECONNRESET || res == -ECONNABORTED || res == -ESHUTDOWN)) {
        if (message) snprintf(errbuf, sizeof errbuf, "%s", message);
        atomic_store_explicit(&core_disconnected, 1, memory_order_release);
        wake_worker();
    }
}

static const struct pw_core_events core_events = {
    .version = PW_VERSION_CORE_EVENTS,
    .error = on_core_error,
};

static const struct pw_stream_events capture_events = {
    .version = PW_VERSION_STREAM_EVENTS,
    .param_changed = on_capture_param,
    .process = on_capture_process,
    .state_changed = on_capture_state,
};

static const struct pw_stream_events source_events = {
    .version = PW_VERSION_STREAM_EVENTS,
    .param_changed = on_source_param,
    .process = on_source_process,
    .state_changed = on_source_state,
};

static const struct pw_stream_events listen_events = {
    .version = PW_VERSION_STREAM_EVENTS,
    .param_changed = on_listen_param,
    .process = on_listen_process,
    .state_changed = on_listen_state,
};

/* All streams share the context NearMic opened, so they share its data loops.
   pw_stream_new_simple() would give every stream a private context with its
   own data loop, and those ask RTKit for realtime priority. */
static struct pw_stream *make_stream(const char *name, struct pw_properties *props, const struct pw_stream_events *events, struct spa_hook *listener) {
    struct pw_stream *stream = api.pw_stream_new(core, name, props);
    if (!stream) return NULL;
    api.pw_stream_add_listener(stream, listener, events, NULL);
    return stream;
}

/* The capture stream is rebuilt (not re-targeted) because PipeWire streams
   cannot change TARGET_OBJECT after connect. An empty target must not
   autoconnect: NearMic is often the default source, and autoconnect would
   feed the virtual mic back into itself. */
static int capture_connect(const char *target_node) {
    uint8_t cap_buf[1024];
    struct spa_pod_builder cap_b = SPA_POD_BUILDER_INIT(cap_buf, sizeof cap_buf);
    const struct spa_pod *cap_params[1] = {audio_format(&cap_b)};
    struct pw_properties *cap_props = api.pw_properties_new(
        PW_KEY_MEDIA_TYPE, "Audio",
        PW_KEY_MEDIA_CATEGORY, "Capture",
        PW_KEY_MEDIA_ROLE, "DSP",
        PW_KEY_NODE_NAME, "nearmic-capture",
        /* Wait for a removed target. Falling back could capture NearMic. */
        "node.dont-fallback", "true",
        "node.linger", "true",
        /* Anchor the stream's rate and quantum explicitly. Without this the
           capture node inherits its pace from whatever drives the target
           device, and a replugged headset can leave it following a fraction
           of real time (observed: 12k samples/s of a 48k stream). */
        PW_KEY_NODE_LATENCY, cycle_string(atomic_load_explicit(&low_wanted, memory_order_relaxed)),
        NULL);
    int have_target = target_node && target_node[0] && strcmp(target_node, "nearmic") != 0;
    if (have_target) api.pw_properties_set(cap_props, PW_KEY_TARGET_OBJECT, target_node);
    enum pw_stream_flags cap_flags = PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS | PW_STREAM_FLAG_INACTIVE;
    if (have_target) cap_flags |= PW_STREAM_FLAG_AUTOCONNECT;
    capture = make_stream("nearmic-capture", cap_props, &capture_events, &capture_listener);
    if (!capture || api.pw_stream_connect(capture, PW_DIRECTION_INPUT, PW_ID_ANY, cap_flags, cap_params, 1) != 0) {
        if (capture) api.pw_stream_destroy(capture);
        capture = NULL;
        return -1;
    }
    return 0;
}

int nm_pw_retarget(const char *target_node) {
    if (!loop || !target_node) return -1;
    errbuf[0] = 0;
    api.pw_thread_loop_lock(loop);
    if (capture) {
        api.pw_stream_destroy(capture);
        capture = NULL;
    }
    atomic_store_explicit(&capture_live, 0u, memory_order_release);
    atomic_store_explicit(&capture_error, 0, memory_order_release);
    int rc = capture_connect(target_node);
    /* The new capture starts INACTIVE (see nm_pw_open). When apps are
       already recording NearMic the source stream never changes state
       again, so on_source_state would never activate it - activate here
       from the live state instead. */
    if (rc == 0) {
        sync_capture_active();
        wake_worker();
    }
    api.pw_thread_loop_unlock(loop);
    if (rc != 0) {
        snprintf(errbuf, sizeof errbuf, "capture reconnect to %s failed", target_node);
        return -1;
    }
    return 0;
}

int nm_pw_open(const char *target_node) {
    errbuf[0] = 0;
    atomic_store_explicit(&core_disconnected, 0, memory_order_relaxed);
    atomic_store_explicit(&capture_error, 0, memory_order_relaxed);
    if (load_api() != 0) return -1;
    int argc = 0;
    api.pw_init(&argc, NULL);
    loop = api.pw_thread_loop_new("nearmic", NULL);
    if (!loop) {
        snprintf(errbuf, sizeof errbuf, "pw_thread_loop_new failed");
        return -1;
    }
    /* NearMic's data loops stay on normal scheduling. PipeWire would ask
       RTKit for realtime priority for them otherwise, and its module-rt
       lowers RLIMIT_RTTIME to 0 in every client while RTKit is running; the
       kernel then kills the whole process (SIGKILL, nothing in the journal)
       the first time such a thread is still running at a scheduler tick.
       The callbacks only copy samples, and the jitter reserve covers their
       timing. pw_context_new takes the properties. */
    struct pw_properties *ctx_props = api.pw_properties_new("loop.rt-prio", "0", NULL);
    context = api.pw_context_new(api.pw_thread_loop_get_loop(loop), ctx_props, 0);
    if (!context) {
        snprintf(errbuf, sizeof errbuf, "pw_context_new failed");
        return -1;
    }
    if (api.pw_thread_loop_start(loop) != 0) {
        snprintf(errbuf, sizeof errbuf, "pw_thread_loop_start failed");
        return -1;
    }
    api.pw_thread_loop_lock(loop);
    core = api.pw_context_connect(context, NULL, 0);
    if (!core) {
        snprintf(errbuf, sizeof errbuf, "PipeWire is not running (%s)", strerror(errno));
        api.pw_thread_loop_unlock(loop);
        return -1;
    }
    pw_core_add_listener(core, &core_listener, &core_events, NULL);

    if (capture_connect(target_node) != 0) {
        snprintf(errbuf, sizeof errbuf, "capture stream failed");
        api.pw_thread_loop_unlock(loop);
        return -1;
    }

    uint8_t src_buf[1024];
    struct spa_pod_builder src_b = SPA_POD_BUILDER_INIT(src_buf, sizeof src_buf);
    const struct spa_pod *src_params[1] = {audio_format(&src_b)};
    struct pw_properties *src_props = api.pw_properties_new(
        PW_KEY_MEDIA_CLASS, "Audio/Source",
        PW_KEY_NODE_NAME, "nearmic",
        PW_KEY_NODE_DESCRIPTION, "NearMic",
        PW_KEY_MEDIA_ROLE, "Communication",
        /* Asking for the same cycle as the capture stream keeps the graph at
           it while an app records NearMic, instead of the default quantum. */
        PW_KEY_NODE_LATENCY, cycle_string(atomic_load_explicit(&low_wanted, memory_order_relaxed)),
        NULL);
    source = make_stream("NearMic", src_props, &source_events, &source_listener);
    if (!source || api.pw_stream_connect(source, PW_DIRECTION_OUTPUT, PW_ID_ANY,
                                         PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS,
                                         src_params, 1) != 0) {
        snprintf(errbuf, sizeof errbuf, "virtual microphone stream failed");
        api.pw_thread_loop_unlock(loop);
        return -1;
    }

    uint8_t ls_buf[1024];
    struct spa_pod_builder ls_b = SPA_POD_BUILDER_INIT(ls_buf, sizeof ls_buf);
    const struct spa_pod *ls_params[1] = {audio_format(&ls_b)};
    struct pw_properties *ls_props = api.pw_properties_new(
        PW_KEY_MEDIA_TYPE, "Audio",
        PW_KEY_MEDIA_CATEGORY, "Playback",
        PW_KEY_MEDIA_ROLE, "Communication",
        PW_KEY_NODE_NAME, "nearmic-listen",
        PW_KEY_NODE_LATENCY, cycle_string(atomic_load_explicit(&low_wanted, memory_order_relaxed)),
        NULL);
    listen = make_stream("nearmic-listen", ls_props, &listen_events, &listen_listener);
    if (!listen || api.pw_stream_connect(listen, PW_DIRECTION_OUTPUT, PW_ID_ANY,
                                         PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS | PW_STREAM_FLAG_INACTIVE,
                                         ls_params, 1) != 0) {
        snprintf(errbuf, sizeof errbuf, "listen stream failed");
        api.pw_thread_loop_unlock(loop);
        return -1;
    }
    api.pw_thread_loop_unlock(loop);
    {
        /* The streams are open: record the cycle they were given and fill the
           startup reserve (at least 512 samples so a 480-sample frame burst
           never underruns on the first cycle before the drift servo settles). */
        uint32_t prefill = atomic_load_explicit(&reserve_target, memory_order_relaxed);
        if (prefill < 512) prefill = 512;
        atomic_store_explicit(&out_prefill, prefill, memory_order_relaxed);
        atomic_store_explicit(&low_applied, atomic_load_explicit(&low_wanted, memory_order_relaxed), memory_order_relaxed);
        static const float silence[RESERVE_NORMAL] = {0};
        uint32_t left = prefill;
        while (left > 0) {
            uint32_t n = left < RESERVE_NORMAL ? left : RESERVE_NORMAL;
            ring_write(&out_ring, silence, n);
            left -= n;
        }
    }
    return 0;
}

void nm_pw_close(void) {
    if (loop) api.pw_thread_loop_lock(loop);
    if (listen) api.pw_stream_destroy(listen);
    if (source) api.pw_stream_destroy(source);
    if (capture) api.pw_stream_destroy(capture);
    listen = source = capture = NULL;
    atomic_store_explicit(&capture_live, 0u, memory_order_release);
    if (core) {
        spa_hook_remove(&core_listener);
        api.pw_core_disconnect(core);
    }
    core = NULL;
    if (loop) api.pw_thread_loop_unlock(loop);
    if (loop) {
        api.pw_thread_loop_stop(loop);
        if (context) api.pw_context_destroy(context);
        context = NULL;
        api.pw_thread_loop_destroy(loop);
        loop = NULL;
    }
    if (api.pw_deinit) api.pw_deinit();
    if (lib) dlclose(lib);
    lib = NULL;
}

int nm_pw_disconnected(void) { return atomic_load_explicit(&core_disconnected, memory_order_acquire) ? 1 : 0; }

const char *nm_pw_last_error(void) { return errbuf; }

uint32_t nm_pw_node_id(void) { return atomic_load_explicit(&node_id, memory_order_acquire); }

uint32_t nm_in_read(float *dst, uint32_t n) { uint32_t got = ring_read(&in_ring, dst, n); atomic_fetch_add_explicit(&in_total, got, memory_order_relaxed); return got; }
uint32_t nm_out_write(const float *src, uint32_t n) { uint32_t put = ring_write(&out_ring, src, n); atomic_fetch_add_explicit(&out_total, put, memory_order_relaxed); return put; }
uint32_t nm_listen_write(const float *src, uint32_t n) { return ring_write(&listen_ring, src, n); }
int nm_source_streaming(void) { return atomic_load_explicit(&source_live, memory_order_acquire) ? 1 : 0; }
int nm_capture_streaming(void) { return atomic_load_explicit(&capture_live, memory_order_acquire) ? 1 : 0; }
int nm_capture_error(void) { return atomic_load_explicit(&capture_error, memory_order_acquire) ? 1 : 0; }
uint64_t nm_capture_total(void) { return atomic_load_explicit(&capture_total, memory_order_relaxed); }

void nm_set_listen(int enabled) {
    listen_wanted = enabled;
    if (!loop || !listen) return;
    api.pw_thread_loop_lock(loop);
    api.pw_stream_set_active(listen, enabled);
    sync_capture_active();
    wake_worker();
    api.pw_thread_loop_unlock(loop);
}

/* ---------------------------------------------------------------- latency */

void nm_pw_set_low_latency(int low) {
    low = low ? 1 : 0;
    atomic_store_explicit(&low_wanted, low, memory_order_release);
    atomic_store_explicit(&reserve_target, low ? RESERVE_LOW : RESERVE_NORMAL, memory_order_relaxed);
}

uint32_t nm_pw_reserve(void) { return atomic_load_explicit(&reserve_target, memory_order_relaxed); }

/* The PipeWire cycle the open streams ask for. */
uint32_t nm_pw_cycle(void) {
    return atomic_load_explicit(&low_applied, memory_order_acquire) ? CYCLE_LOW : CYCLE_NORMAL;
}

uint32_t nm_last_request(void) { return atomic_load_explicit(&last_request, memory_order_relaxed); }

/* Ring level at the consumer's last read, and how many reads happened so far. */
uint32_t nm_served_level(void) { return atomic_load_explicit(&served_level, memory_order_relaxed); }

uint32_t nm_served_reads(void) { return atomic_load_explicit(&served_reads, memory_order_relaxed); }

/* Runs on the PipeWire thread: pw_stream_update_properties refuses calls from
   any other thread. */
static int apply_cycle(struct spa_loop *loop, bool async, uint32_t seq, const void *data, size_t size, void *user_data) {
    (void)loop;
    (void)async;
    (void)seq;
    (void)size;
    struct spa_dict_item item = SPA_DICT_ITEM_INIT(PW_KEY_NODE_LATENCY, data);
    struct spa_dict dict = SPA_DICT_INIT(&item, 1);
    api.pw_stream_update_properties(user_data, &dict);
    return 0;
}

static void move_cycle(struct pw_stream *stream, const char *cycle) {
    if (!stream) return;
    pw_loop_invoke(api.pw_thread_loop_get_loop(loop), apply_cycle, SPA_ID_INVALID,
                   cycle, strlen(cycle) + 1, true, stream);
}

/* The worker calls this every loop. A mode change moves the reserve at once
   and the PipeWire cycle when the ring can take it. */
void nm_pw_sync_latency(uint32_t out_level) {
    int want = atomic_load_explicit(&low_wanted, memory_order_acquire);
    if (want == atomic_load_explicit(&low_applied, memory_order_acquire) || !loop) return;
    /* Going low can happen at once: the reserve shrinks around a cycle that
       is shrinking too. Going back to normal waits until the ring has risen
       to the larger reserve, so the first wider cycle cannot underrun. */
    if (!want && out_level + 128 < atomic_load_explicit(&reserve_target, memory_order_relaxed)) return;
    const char *cycle = cycle_string(want);
    move_cycle(capture, cycle);
    move_cycle(source, cycle);
    move_cycle(listen, cycle);
    atomic_store_explicit(&low_applied, want, memory_order_release);
}

int nm_listen_streaming(void) { return atomic_load_explicit(&listen_live, memory_order_acquire) ? 1 : 0; }

uint32_t nm_listen_level(void) { return ring_count(&listen_ring); }

/* Discard up to n of the oldest monitor samples. The monitor callback moves
   the same read cursor, so this takes the loop lock to stay single-writer. */
uint32_t nm_listen_drop(uint32_t n) {
    if (loop) api.pw_thread_loop_lock(loop);
    uint32_t have = ring_count(&listen_ring);
    if (n > have) n = have;
    uint32_t r = atomic_load_explicit(&listen_ring.r, memory_order_relaxed);
    atomic_store_explicit(&listen_ring.r, (r + n) & RING_MASK, memory_order_release);
    if (loop) api.pw_thread_loop_unlock(loop);
    return n;
}

/* PipeWire's estimate of the path between NearMic and the devices, in
   samples at 48 kHz: -1 when a stream is not running or PipeWire is too old
   to report it. The time audio waits inside NearMic is not included. */
static int64_t stream_delay(struct pw_stream *stream) {
    struct pw_time t;
    if (api.pw_stream_get_time_n(stream, &t, sizeof t) != 0 || t.rate.denom == 0 || t.rate.num <= 0 || t.delay < 0) return -1;
    __int128 samples = (__int128)t.delay * 48000 * t.rate.num / t.rate.denom;
    return samples <= INT64_MAX ? (int64_t)samples : -1;
}

void nm_pw_latency(int64_t *in_delay, int64_t *out_delay, int64_t *listen_delay) {
    *in_delay = *out_delay = *listen_delay = -1;
    if (!loop || !api.pw_stream_get_time_n) return;
    int running = atomic_load_explicit(&source_live, memory_order_acquire) ||
        atomic_load_explicit(&listen_live, memory_order_acquire);
    api.pw_thread_loop_lock(loop);
    if (capture && running) *in_delay = stream_delay(capture);
    if (source && atomic_load_explicit(&source_live, memory_order_relaxed)) *out_delay = stream_delay(source);
    if (listen && atomic_load_explicit(&listen_live, memory_order_relaxed)) *listen_delay = stream_delay(listen);
    api.pw_thread_loop_unlock(loop);
}

uint64_t nm_underruns(void) { return atomic_load_explicit(&underrun_count, memory_order_relaxed); }

uint32_t nm_max_request(void) { return atomic_load_explicit(&max_request, memory_order_relaxed); }

uint64_t nm_missing(void) { return atomic_load_explicit(&missing_total, memory_order_relaxed); }

uint32_t nm_out_level(void) { return ring_count(&out_ring); }
/* Discard up to n of the oldest source samples (single consumer: the worker).
   They count as served, so what applications may read stays what was written.
   A source callback moves the same read cursor, hence the loop lock. */
uint32_t nm_out_drop(uint32_t n) {
    if (loop) api.pw_thread_loop_lock(loop);
    uint32_t have = ring_count(&out_ring);
    if (n > have) n = have;
    uint32_t r = atomic_load_explicit(&out_ring.r, memory_order_relaxed);
    atomic_store_explicit(&out_ring.r, (r + n) & RING_MASK, memory_order_release);
    atomic_fetch_add_explicit(&served_total, n, memory_order_relaxed);
    if (loop) api.pw_thread_loop_unlock(loop);
    return n;
}
uint32_t nm_in_level(void) { return ring_count(&in_ring); }
/* Discard up to n of the oldest captured samples (single consumer: the worker). */
uint32_t nm_in_drop(uint32_t n) {
    uint32_t have = ring_count(&in_ring);
    if (n > have) n = have;
    uint32_t r = atomic_load_explicit(&in_ring.r, memory_order_relaxed);
    atomic_store_explicit(&in_ring.r, (r + n) & RING_MASK, memory_order_release);
    return n;
}

uint64_t nm_in_total(void) { return atomic_load_explicit(&in_total, memory_order_relaxed); }
uint64_t nm_out_total(void) { return atomic_load_explicit(&out_total, memory_order_relaxed); }
uint64_t nm_played_total(void) { return atomic_load_explicit(&played_total, memory_order_relaxed); }

uint32_t nm_out_take_refill(void) {
    return atomic_exchange_explicit(&refill_request, 0, memory_order_acq_rel);
}

long nm_clk_tck(void) { return sysconf(_SC_CLK_TCK); }
