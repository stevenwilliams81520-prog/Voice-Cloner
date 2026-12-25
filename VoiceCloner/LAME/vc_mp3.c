#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "lame.h"
#include "vc_mp3.h"

int vc_write_mp3(const float *samples, int count, int sampleRate, int kbps, const char *path) {
    if (!samples || count <= 0 || !path) return -1;
    lame_global_flags *gf = lame_init();
    if (!gf) return -2;
    lame_set_num_channels(gf, 1);
    lame_set_mode(gf, MONO);
    lame_set_in_samplerate(gf, sampleRate);
    lame_set_out_samplerate(gf, sampleRate);
    lame_set_VBR(gf, vbr_off);          /* constant bitrate */
    lame_set_brate(gf, kbps);
    lame_set_quality(gf, 2);            /* 0 best ... 9 fastest; 2 = high quality */
    lame_set_bWriteVbrTag(gf, 1);       /* info tag: exact length, lets players trim padding */
    lame_set_write_id3tag_automatic(gf, 0);
    if (lame_init_params(gf) < 0) { lame_close(gf); return -3; }

    size_t cap = (size_t)(1.25 * count) + 7200 + 2048;
    unsigned char *buf = (unsigned char *)malloc(cap);
    if (!buf) { lame_close(gf); return -4; }
    /* mono: the right channel buffer is ignored */
    int n = lame_encode_buffer_ieee_float(gf, samples, samples, count, buf, (int)cap);
    if (n < 0) { free(buf); lame_close(gf); return -5; }
    int m = lame_encode_flush(gf, buf + n, (int)(cap - (size_t)n));
    if (m < 0) { free(buf); lame_close(gf); return -6; }
    size_t total = (size_t)n + (size_t)m;

    /* the stream starts with a placeholder frame; replace it with the finished info tag */
    unsigned char tag[2880];
    size_t tagLen = lame_get_lametag_frame(gf, tag, sizeof tag);
    if (tagLen > 0 && tagLen <= total) memcpy(buf, tag, tagLen);
    lame_close(gf);

    FILE *f = fopen(path, "wb");
    if (!f) { free(buf); return -7; }
    size_t w = fwrite(buf, 1, total, f);
    int bad = (fclose(f) != 0) || (w != total);
    free(buf);
    return bad ? -8 : 0;
}
