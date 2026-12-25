#ifndef VC_MP3_H
#define VC_MP3_H
/// Encodes mono float samples (-1...1) to a constant-bitrate MP3 file with LAME.
/// Writes `path`; returns 0 on success, or a negative error code.
int vc_write_mp3(const float *samples, int count, int sampleRate, int kbps, const char *path);
#endif
