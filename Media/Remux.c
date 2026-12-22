#include "Remux.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/common.h>
#include <libavutil/error.h>
#include <libavutil/timestamp.h>

typedef struct {
    int input_index;
    int output_index;
    unsigned int packets;
    int64_t first_dts;
    int64_t last_dts;
    int64_t end_pts;
} Track;

static int add_track(AVFormatContext *input, AVFormatContext *output, Track *track, int index)
{
    AVStream *source = input->streams[index];
    if (avformat_query_codec(output->oformat, source->codecpar->codec_id, FF_COMPLIANCE_NORMAL) == 0)
        return AVERROR(ENOSYS);
    AVStream *target = avformat_new_stream(output, NULL);
    if (!target)
        return AVERROR(ENOMEM);
    int status = avcodec_parameters_copy(target->codecpar, source->codecpar);
    if (status < 0)
        return status;
    target->codecpar->codec_tag = 0;
    target->time_base = source->time_base;
    target->avg_frame_rate = source->avg_frame_rate;
    target->sample_aspect_ratio = source->sample_aspect_ratio;
    av_dict_copy(&target->metadata, source->metadata, 0);
    track->input_index = index;
    track->output_index = target->index;
    track->first_dts = AV_NOPTS_VALUE;
    track->last_dts = AV_NOPTS_VALUE;
    track->end_pts = AV_NOPTS_VALUE;
    return 0;
}

static int preferred_audio(AVFormatContext *input, int video_index, int external_audio)
{
    if (external_audio) {
        for (unsigned int i = 0; i < input->nb_streams; ++i) {
            const AVStream *stream = input->streams[i];
            if (stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO &&
                (stream->disposition & AV_DISPOSITION_DEFAULT))
                return (int)i;
        }
    }
    return av_find_best_stream(input, AVMEDIA_TYPE_AUDIO, -1, video_index, NULL, 0);
}

int hls_make_mp4(const char *input_path, const char *output_path, int external_audio,
                 double expected_duration, int (*cancelled)(void *), void *opaque,
                 char *message, size_t message_size)
{
    int status = AVERROR(ENOMEM);
    const char *stage = "读取本地分片";
    AVFormatContext *input = avformat_alloc_context();
    AVFormatContext *output = NULL;
    AVPacket *packet = av_packet_alloc();
    AVDictionary *options = NULL;
    AVIOInterruptCB interrupt = { cancelled, opaque };
    Track tracks[2] = {0};
    int count = 0;
    if (!input || !packet)
        goto done;
    input->interrupt_callback = interrupt;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    const AVInputFormat *hls = av_find_input_format("hls");
    if (!hls) {
        status = AVERROR_DEMUXER_NOT_FOUND;
        goto done;
    }
    status = avformat_open_input(&input, input_path, hls, &options);
    av_dict_free(&options);
    if (status < 0)
        goto done;
    status = avformat_find_stream_info(input, NULL);
    if (status < 0)
        goto done;

    stage = "识别视频和音频轨道";
    int video = av_find_best_stream(input, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video < 0) {
        status = video;
        goto done;
    }
    int audio = preferred_audio(input, video, external_audio);
    if (audio < 0 && external_audio) {
        status = audio;
        goto done;
    }

    stage = "创建 MP4 文件";
    status = avformat_alloc_output_context2(&output, NULL, "mp4", output_path);
    if (status < 0)
        goto done;
    output->interrupt_callback = interrupt;
    status = add_track(input, output, &tracks[count++], video);
    if (status < 0)
        goto done;
    if (audio >= 0) {
        status = add_track(input, output, &tracks[count++], audio);
        if (status < 0)
            goto done;
    }
    status = avio_open2(&output->pb, output_path, AVIO_FLAG_WRITE, &interrupt, NULL);
    if (status < 0)
        goto done;
    av_dict_set(&options, "movflags", "+faststart", 0);
    status = avformat_write_header(output, &options);
    av_dict_free(&options);
    if (status < 0)
        goto done;

    stage = "写入音视频";
    for (;;) {
        if (cancelled && cancelled(opaque)) {
            status = AVERROR_EXIT;
            goto done;
        }
        status = av_read_frame(input, packet);
        if (status == AVERROR_EOF)
            break;
        if (status < 0)
            goto done;
        Track *track = NULL;
        for (int i = 0; i < count; ++i) {
            if (tracks[i].input_index == packet->stream_index) {
                track = &tracks[i];
                break;
            }
        }
        if (!track) {
            av_packet_unref(packet);
            continue;
        }
        av_packet_rescale_ts(packet, input->streams[track->input_index]->time_base,
                             output->streams[track->output_index]->time_base);
        if (packet->dts != AV_NOPTS_VALUE) {
            if (track->last_dts != AV_NOPTS_VALUE && packet->dts < track->last_dts) {
                stage = "分片时间戳倒退";
                status = AVERROR_INVALIDDATA;
                goto done;
            }
            if (track->first_dts == AV_NOPTS_VALUE)
                track->first_dts = packet->dts;
            track->last_dts = packet->dts;
        }
        if (packet->pts != AV_NOPTS_VALUE &&
            (track->end_pts == AV_NOPTS_VALUE || packet->pts > track->end_pts))
            track->end_pts = av_sat_add64(packet->pts, packet->duration > 0 ? packet->duration : 0);
        packet->stream_index = track->output_index;
        packet->pos = -1;
        status = av_interleaved_write_frame(output, packet);
        if (status < 0)
            goto done;
        track->packets++;
    }

    stage = "校验 MP4 音视频完整性";
    for (int i = 0; i < count; ++i) {
        const Track *track = &tracks[i];
        if (!track->packets || track->first_dts == AV_NOPTS_VALUE || track->end_pts == AV_NOPTS_VALUE) {
            status = AVERROR_INVALIDDATA;
            goto done;
        }
        double duration = ((double)track->end_pts - (double)track->first_dts) *
                          av_q2d(output->streams[track->output_index]->time_base);
        if (expected_duration > 0 && fabs(duration - expected_duration) > fmax(2.0, expected_duration * 0.08)) {
            status = AVERROR_INVALIDDATA;
            goto done;
        }
    }
    stage = "完成 MP4 文件";
    status = av_write_trailer(output);
    if (status >= 0)
        status = avio_closep(&output->pb);

done:
    if (status < 0 && message && message_size) {
        char description[AV_ERROR_MAX_STRING_SIZE];
        av_strerror(status, description, sizeof(description));
        snprintf(message, message_size, "%s（%s）", stage, description);
    }
    av_dict_free(&options);
    av_packet_free(&packet);
    avformat_close_input(&input);
    if (output) {
        if (output->pb)
            avio_closep(&output->pb);
        avformat_free_context(output);
    }
    return status;
}
