#pragma once
#include <stdint.h>

int nm_pw_open(const char *target_node);
void nm_pw_close(void);
int nm_pw_disconnected(void);
void nm_pw_wait(uint32_t timeout_ms);
void nm_pw_wake(void);
const char *nm_pw_last_error(void);
uint32_t nm_pw_node_id(void);

uint32_t nm_in_read(float *dst, uint32_t n);
uint32_t nm_out_write(const float *src, uint32_t n);
uint32_t nm_listen_write(const float *src, uint32_t n);
int nm_source_streaming(void);
int nm_capture_streaming(void);
int nm_capture_error(void);
uint64_t nm_capture_total(void);
void nm_set_listen(int enabled);
/* The monitor stream is running (audio is reaching the default sink). */
int nm_listen_streaming(void);
uint32_t nm_listen_level(void);
uint32_t nm_listen_drop(uint32_t n);

/* Latency modes. low asks PipeWire for a 256-sample cycle and keeps a 10.7 ms
   reserve; normal keeps the original 512 samples and 16 ms. Call
   nm_pw_set_low_latency before nm_pw_open to pick what the streams come up
   with, or later to switch: the reserve moves at once, and the worker's next
   nm_pw_sync_latency moves the streams once the ring is ready for them. */
void nm_pw_set_low_latency(int low);
void nm_pw_sync_latency(uint32_t out_level);
/* Output ring reserve the worker holds, in samples. */
uint32_t nm_pw_reserve(void);
/* PipeWire cycle the open streams ask for, in samples. */
uint32_t nm_pw_cycle(void);
/* What the last output cycle actually asked for, in samples; 0 before any. */
uint32_t nm_last_request(void);
/* Ring level at the consumer's last read, and how many reads happened so far. */
uint32_t nm_served_level(void);
uint32_t nm_served_reads(void);
/* PipeWire's estimate of the path to and from the devices, in samples at
   48 kHz; -1 when a stream is not running or PipeWire does not report it. */
void nm_pw_latency(int64_t *in_delay, int64_t *out_delay, int64_t *listen_delay);
uint64_t nm_underruns(void);
uint32_t nm_max_request(void);
uint64_t nm_missing(void);
uint32_t nm_out_take_refill(void);
uint32_t nm_out_level(void);
uint32_t nm_out_drop(uint32_t n);
uint64_t nm_in_total(void);
uint64_t nm_out_total(void);
uint64_t nm_played_total(void);
long nm_clk_tck(void);
