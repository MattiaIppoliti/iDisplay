#ifndef TB_VIDEO_PIPELINE_H
#define TB_VIDEO_PIPELINE_H
#include <CoreVideo/CoreVideo.h>
#include <stddef.h>
#include <stdint.h>

struct tb_video;
struct tb_video *tb_video_create(void);
/* 0 accepted, 1 skipped until a new keyframe, -1 session error. */
int tb_video_submit(struct tb_video *video, uint8_t type, const uint8_t *bytes, size_t size, int64_t stamp);
/* Caller owns the newest decoded surface. Presentation stays on SDL's thread. */
CVPixelBufferRef tb_video_take(struct tb_video *video, int64_t *stamp, uint64_t *decoded, uint64_t *skipped);
void tb_video_reset(struct tb_video *video);
void tb_video_destroy(struct tb_video *video);
#endif
