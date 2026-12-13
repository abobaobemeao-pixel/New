#include "Remux.h"
#include <libavformat/avformat.h>
#include <libavcodec/packet.h>
#include <libavutil/mathematics.h>

// One packet per input keeps separate audio and presentation tracks interleaved
// without buffering a lecture. A single input may carry both tracks.
typedef struct {
    AVFormatContext *file;
    AVPacket *packet;
    int video, audio;
    int64_t origin;
} Source;

static int loadSource(Source *s, const char *path, int video, int audio) {
    if (!path || path[0] != '/') return AVERROR(EINVAL);
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "protocol_whitelist", "file", 0);
    int rc = avformat_open_input(&s->file, path, NULL, &opts);
    av_dict_free(&opts);
    if (rc < 0) return rc;
    rc = avformat_find_stream_info(s->file, NULL);
    if (rc < 0) return rc;
    s->video = s->audio = -1;
    for (unsigned i = 0; i < s->file->nb_streams; i++) {
        AVStream *stream = s->file->streams[i];
        if (video && s->video < 0 && stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
            !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) s->video = i;
        if (audio && s->audio < 0 && stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) s->audio = i;
    }
    if ((video && s->video < 0) || (!video && s->audio < 0)) return AVERROR_STREAM_NOT_FOUND;
    s->origin = s->file->start_time;
    s->packet = av_packet_alloc();
    return s->packet ? 0 : AVERROR(ENOMEM);
}

static int addTrack(AVFormatContext *out, Source *s, int index) {
    AVStream *in = s->file->streams[index];
    AVStream *track = avformat_new_stream(out, NULL);
    if (!track) return AVERROR(ENOMEM);
    int rc = avcodec_parameters_copy(track->codecpar, in->codecpar);
    if (rc < 0) return rc;
    track->codecpar->codec_tag = 0;
    track->time_base = in->time_base;
    track->avg_frame_rate = in->avg_frame_rate;
    return 0;
}

// Return 1 for a packet, 0 at EOF and a negative FFmpeg error otherwise.
static int nextPacket(Source *s, AVFormatContext *out, int32_t (*cancelled)(void)) {
    AVPacket *p = s->packet;
    for (;;) {
        if (cancelled()) return AVERROR_EXIT;
        int rc = av_read_frame(s->file, p);
        if (rc == AVERROR_EOF) return 0;
        if (rc < 0) return rc;
        if (p->stream_index == s->video || p->stream_index == s->audio) break;
        av_packet_unref(p);
    }
    AVRational tb = s->file->streams[p->stream_index]->time_base;
    if (p->dts == AV_NOPTS_VALUE) p->dts = p->pts;
    if (p->pts == AV_NOPTS_VALUE) p->pts = p->dts;
    if (p->dts == AV_NOPTS_VALUE) return AVERROR_INVALIDDATA;
    if (s->origin == AV_NOPTS_VALUE) s->origin = av_rescale_q(p->pts, tb, AV_TIME_BASE_Q);
    int64_t offset = av_rescale_q(s->origin, AV_TIME_BASE_Q, tb);
    p->pts -= offset;
    p->dts -= offset;
    p->stream_index = p->stream_index == s->video ? 0 : 1;
    p->pos = -1;
    av_packet_rescale_ts(p, tb, out->streams[p->stream_index]->time_base);
    return 1;
}

#define CHECK(expr) do { rc = (expr); if (rc < 0) goto cleanup; } while (0)
int32_t CSRemux(const char *video, const char *audio, const char *output, int32_t (*cancelled)(void)) {
    Source src[2] = {0};
    AVFormatContext *out = NULL;
    int rc = 0, ready[2] = {0}, seen[2] = {0};
    if (!output || output[0] != '/' || !cancelled) return AVERROR(EINVAL);
    if (cancelled()) return AVERROR_EXIT;
    CHECK(loadSource(&src[0], video, 1, !audio));
    if (audio) CHECK(loadSource(&src[1], audio, 0, 1));
    Source *sound = &src[audio ? 1 : 0];
    CHECK(avformat_alloc_output_context2(&out, NULL, "mp4", output));
    CHECK(addTrack(out, &src[0], src[0].video));
    if (sound->audio >= 0) CHECK(addTrack(out, sound, sound->audio));
    CHECK(avio_open(&out->pb, output, AVIO_FLAG_WRITE));
    // The MP4 muxer applies aac_adtstoasc automatically for ADTS packets.
    out->flags |= AVFMT_FLAG_AUTO_BSF;
    CHECK(avformat_write_header(out, NULL));
    for (int i = 0; i < (audio ? 2 : 1); ++i) {
        CHECK(nextPacket(&src[i], out, cancelled));
        ready[i] = rc;
    }
    while (ready[0] || ready[1]) {
        int i = ready[0] ? 0 : 1;
        if (ready[0] && ready[1] &&
            av_compare_ts(src[0].packet->dts, out->streams[0]->time_base,
                          src[1].packet->dts, out->streams[1]->time_base) > 0) i = 1;
        AVPacket *packet = src[i].packet;
        seen[packet->stream_index] = 1;
        CHECK(av_interleaved_write_frame(out, packet));
        CHECK(nextPacket(&src[i], out, cancelled));
        ready[i] = rc;
    }
    if (!seen[0] || (sound->audio >= 0 && !seen[1])) { rc = AVERROR_INVALIDDATA; goto cleanup; }
    CHECK(av_write_trailer(out));
cleanup:
    if (out) {
        if (out->pb) {
            int closeResult = avio_closep(&out->pb);
            if (rc >= 0) rc = closeResult;
        }
        avformat_free_context(out);
    }
    for (int i = 0; i < 2; i++) {
        av_packet_free(&src[i].packet);
        avformat_close_input(&src[i].file);
    }
    return rc;
}
