#include "voxa.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define QUEUE_LIMIT (16000 * 2 * 12)
// The daemon stops after 570 seconds. Leave room for the final microphone drain.
#define RECORDING_BYTES (16000 * 2 * 571)
#define WAV_HEADER 44
#ifdef VOXA_TESTING
#define UPLOAD_TIMEOUT_MS 2000L
#else
#define UPLOAD_TIMEOUT_MS 120000L
#endif
#define MESSAGE_LIMIT (1024 * 1024)
#define FRAME 6400
// Scribe commits on its own after about 36 seconds. Committing earlier, at a pause, keeps
// one transcript per commit sent, so the last one is recognizable.
#define SEGMENT_MIN (16000 * 2 * 20)
#define SEGMENT_MAX (16000 * 2 * 30)

typedef struct {
    size_t audio_len, total;
    char incoming[MESSAGE_LIMIT + 1];
    size_t incoming_len;
    char *outgoing;
    size_t out_len, out_offset;
    bool ready, commit_sent, commit_frame;
    double commit_time;
    unsigned pending_commits;
    size_t segment_len;
    double segment_level;
    char *transcript;
    unsigned char audio[];
} Stream;

static char *base64(const unsigned char *data, size_t n) {
    static const char chars[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    char *out = malloc(4 * ((n + 2) / 3) + 1);
    if (!out) return NULL;
    size_t p = 0;
    for (size_t i = 0; i < n; i += 3) {
        unsigned x = (unsigned)data[i] << 16;
        if (i+1 < n) x |= (unsigned)data[i+1] << 8;
        if (i+2 < n) x |= data[i+2];
        out[p++] = chars[(x >> 18) & 63]; out[p++] = chars[(x >> 12) & 63];
        out[p++] = i+1 < n ? chars[(x >> 6) & 63] : '=';
        out[p++] = i+2 < n ? chars[x & 63] : '=';
    }
    out[p] = 0; return out;
}
static bool ends_segment(Stream *s) {
    int16_t samples[FRAME/2];
    memcpy(samples, s->audio, FRAME);
    double level = 0;
    for (size_t i = 0; i < FRAME/2; i++) level += abs(samples[i]);
    s->segment_len += FRAME; s->segment_level += level;
    double average = s->segment_level*FRAME/(double)s->segment_len;
    bool paused = s->segment_len >= SEGMENT_MIN && level < average/3;
    if (!paused && s->segment_len < SEGMENT_MAX) return false;
    s->segment_len = 0; s->segment_level = 0;
    return true;
}
static int queue_frame(Stream *s, size_t n, bool final) {
    bool commit = final || ends_segment(s);
    char *encoded = base64(s->audio, n), *message = NULL;
    if (!encoded) return -1;
    int len = asprintf(&message, "{\"message_type\":\"input_audio_chunk\",\"audio_base_64\":\"%s\",\"sample_rate\":16000,\"commit\":%s}", encoded, commit ? "true" : "false");
    free(encoded);
    if (len < 0) return -1;
    memmove(s->audio, s->audio+n, s->audio_len-n); s->audio_len -= n;
    if (commit) s->pending_commits++;
    s->outgoing = message; s->out_len = (size_t)len; s->out_offset = 0; s->commit_frame = final;
    return 0;
}
static int add_segment(Stream *s, json_object *value) {
    if (!json_object_is_type(value, json_type_string) ||
        strlen(json_object_get_string(value)) != (size_t)json_object_get_string_len(value)) return -1;
    const char *segment = json_object_get_string(value);
    const char *previous = s->transcript ? s->transcript : "";
    bool space = *previous && *segment && !strchr(" \n", previous[strlen(previous)-1]) && !strchr(" \n", *segment);
    if (strlen(previous)+strlen(segment)+1 > MESSAGE_LIMIT) return -1;
    char *next = NULL;
    if (asprintf(&next, "%s%s%s", previous, space ? " " : "", segment) < 0) return -1;
    free(s->transcript); s->transcript = next;
    return 0;
}
static int handle_scribe(Stream *s, json_object *event, char **text) {
    json_object *type = json_object_object_get(event, "message_type");
    const char *name = json_object_is_type(type, json_type_string) ? json_object_get_string(type) : "";
    if (!strcmp(name, "session_started")) s->ready = true;
    else if (!strcmp(name, "committed_transcript")) {
        json_object *value = json_object_object_get(event, "text");
        if (!s->pending_commits || add_segment(s, value)) return -1;
        if (--s->pending_commits || !s->commit_sent) return 0;
        *text = strdup(s->transcript);
        return *text ? 1 : -1;
    } else if (strstr(name, "error")) return -1;
    return 0;
}
static json_object *parse_response(Stream *s) {
    struct json_tokener *tok = json_tokener_new();
    if (!tok) return NULL;
    json_tokener_set_flags(tok, JSON_TOKENER_STRICT | JSON_TOKENER_VALIDATE_UTF8);
    json_object *event = json_tokener_parse_ex(tok, s->incoming, (int)s->incoming_len);
    bool ok = json_tokener_get_error(tok) == json_tokener_success &&
              json_tokener_get_parse_end(tok) == s->incoming_len;
    json_tokener_free(tok);
    s->incoming_len = 0;
    if (!ok || !json_object_is_type(event, json_type_object)) {
        json_object_put(event);
        return NULL;
    }
    return event;
}
static void little_endian32(unsigned char *out, size_t value) {
    for (unsigned i = 0; i < 4; i++) out[i] = (unsigned char)(value >> (8*i));
}
static char *recording_request(const Config *config, Stream *s) {
    // PCM, mono, 16000 Hz, 32000 bytes/sec, 2 bytes/sample, 16 bits.
    static const unsigned char header[WAV_HEADER] =
        "RIFF\0\0\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0"
        "\x80\x3e\0\0\0\x7d\0\0\x02\0\x10\0data\0\0\0\0";
    memcpy(s->audio, header, WAV_HEADER);
    little_endian32(s->audio+4, 36+s->audio_len);
    little_endian32(s->audio+40, s->audio_len);
    char *encoded = base64(s->audio, WAV_HEADER+s->audio_len);
    if (!encoded) return NULL;
    char *request = gemini_request(config, encoded);
    free(encoded);
    return request;
}
static size_t collect_response(char *data, size_t size, size_t count, void *context) {
    Stream *s = context;
    size_t n = size * count;
    if (n > MESSAGE_LIMIT-s->incoming_len) return 0;
    memcpy(s->incoming+s->incoming_len, data, n);
    s->incoming_len += n;
    return n;
}
static char *gemini_transcript(json_object *response) {
    json_object *candidates = json_object_object_get(response, "candidates");
    if (!json_object_is_type(candidates, json_type_array)) return NULL;
    json_object *candidate = json_object_array_get_idx(candidates, 0);
    json_object *reason = json_object_object_get(candidate, "finishReason");
    if (reason && (!json_object_is_type(reason, json_type_string) ||
                   strcmp(json_object_get_string(reason), "STOP"))) return NULL;
    json_object *content = json_object_object_get(candidate, "content");
    json_object *parts = json_object_object_get(content, "parts");
    if (!json_object_is_type(parts, json_type_array) || !json_object_array_length(parts)) return NULL;
    size_t used = 0;
    char *text = malloc(MESSAGE_LIMIT+1);
    if (!text) return NULL;
    for (size_t i = 0; i < json_object_array_length(parts); i++) {
        json_object *value = json_object_object_get(json_object_array_get_idx(parts, i), "text");
        if (!json_object_is_type(value, json_type_string)) { free(text); return NULL; }
        size_t n = (size_t)json_object_get_string_len(value);
        const char *part = json_object_get_string(value);
        if (n > MESSAGE_LIMIT-used || memchr(part, 0, n)) { free(text); return NULL; }
        memcpy(text+used, part, n);
        used += n;
    }
    text[used] = 0;
    trim_whitespace(text);
    return text;
}
static int send_pending(CURL *curl, Stream *s) {
    if (!s->outgoing) return 0;
    size_t sent = 0;
    CURLcode code = curl_ws_send(curl, s->outgoing+s->out_offset, s->out_len-s->out_offset, &sent, 0, CURLWS_TEXT);
    if (code != CURLE_OK && code != CURLE_AGAIN) return -1;
    s->out_offset += sent;
    if (s->out_offset == s->out_len) {
        free(s->outgoing); s->outgoing = NULL;
        if (s->commit_frame) { s->commit_sent = true; s->commit_time = now_ms(); }
    }
    return 0;
}
// Return 1 for a final transcript, 0 for progress, -1 for error.
static int receive(CURL *curl, Stream *s, char **text) {
    for (unsigned i = 0; i < 32; i++) {
        char data[8192]; size_t n = 0;
        const struct curl_ws_frame *meta;
        CURLcode code = curl_ws_recv(curl, data, sizeof(data), &n, &meta);
        if (code == CURLE_AGAIN) return 0;
        if (code != CURLE_OK) return -1;
        if (meta->flags & CURLWS_CLOSE) return -1;
        if (meta->flags & (CURLWS_PING | CURLWS_PONG)) continue;
        if (!(meta->flags & (CURLWS_TEXT | CURLWS_BINARY)) || s->incoming_len+n > MESSAGE_LIMIT) return -1;
        memcpy(s->incoming+s->incoming_len, data, n); s->incoming_len += n;
        if (meta->bytesleft || (meta->flags & CURLWS_CONT)) continue;
        json_object *event = parse_response(s);
        if (!event) return -1;
        int result = handle_scribe(s, event, text);
        json_object_put(event);
        if (result) return result;
    }
    return 0;
}

int session_run(int control, Config *config, const char *test_endpoint, bool print_only) {
    int result = 1, micfd = -1;
    pid_t mic = -1;
    CURL *curl = curl_easy_init();
    CURLM *multi = curl_multi_init();
    bool gemini = config->provider == PROVIDER_GEMINI;
    size_t audio_limit = gemini ? RECORDING_BYTES : QUEUE_LIMIT;
    size_t audio_offset = gemini ? WAV_HEADER : 0;
    Stream *stream = calloc(1, sizeof(*stream)+audio_offset+audio_limit);
    struct curl_slist *headers = NULL;
    char *url = NULL, *text = NULL;
    const char *error = "session initialization failed";
    bool abandoned = false, added = false, connected = false, stopping = false, drained = false;
    double started = now_ms(), stopped = 0, first_pcm = -1, ready_at = -1, drained_at = -1;
    curl_socket_t network = CURL_SOCKET_BAD;
    if (!curl || !multi || !stream) goto cleanup;
    url = transcription_url(curl, config);
    if (!url) goto cleanup;
#ifdef VOXA_TESTING
    if (test_endpoint) {
        char *local = NULL;
        const char *query = strchr(url, '?');
        int n = gemini ? asprintf(&local, "http%s", test_endpoint+2)
                       : asprintf(&local, "%s%s", test_endpoint, query ? query : "");
        if (n < 0) goto cleanup;
        free(url); url = local;
    }
#else
    (void)test_endpoint;
#endif
    char header[4120];
    snprintf(header, sizeof(header), "%s: %s", gemini ? "x-goog-api-key" : "xi-api-key", config->key);
    headers = curl_slist_append(NULL, header);
    secure_clear(header, sizeof(header));
    if (!headers) goto cleanup;
    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    if (gemini) {
        if (!curl_slist_append(headers, "Content-Type: application/json")) goto cleanup;
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, collect_response);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, stream);
    } else curl_easy_setopt(curl, CURLOPT_CONNECT_ONLY, 2L);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, 8000L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, gemini ? UPLOAD_TIMEOUT_MS : 10000L);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 1L);
    curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 2L);
    // No redirects, endpoint override or insecure TLS in the production binary.
    if (!gemini) {
        if (curl_multi_add_handle(multi, curl) != CURLM_OK) goto cleanup;
        added = true;
    }
    mic = microphone_start(config->device, &micfd);
    if (mic < 0) { error = "cannot start microphone"; goto cleanup; }
    if (gemini) ready_at = now_ms()-started;
    nonblock(control);
    fprintf(stderr, "[voxa-c] recording started\n");
    while (!quitting) {
        double now = now_ms();
        if (!gemini && !stream->ready && now-started >= 10000) { error = "transcription session timed out"; goto cleanup; }
        if (!gemini && stopping && now-stopped >= 25000) { error = "stop timed out"; goto cleanup; }
        if (stream->commit_sent && now-stream->commit_time >= 15000) { error = "transcription commit timed out"; goto cleanup; }
        char command[16];
        ssize_t count = read(control, command, sizeof(command));
        if (count == 0) { error = "control disconnected"; abandoned = true; goto cleanup; }
        if (count < 0 && errno != EAGAIN && errno != EINTR) goto cleanup;
        if (count > 0 && memchr(command, 'c', (size_t)count)) {
            fprintf(stderr, "[voxa-c] session cancelled\n");
            result = 2; goto cleanup;
        }
        if (count > 0 && !stopping) {
            stopping = true; stopped = now;
            microphone_stop(mic, micfd);
        }
        if (micfd >= 0) {
            unsigned char data[8192];
            // Bound work so command/timeouts are always serviced.
            for (unsigned i = 0; i < 32; i++) {
                ssize_t n = read(micfd, data, sizeof(data));
                if (n < 0 && (errno == EAGAIN || errno == EINTR)) break;
                if (n < 0) { error = "microphone read failed"; goto cleanup; }
                if (n == 0) {
                    if (!stopping) { error = "microphone exited unexpectedly"; goto cleanup; }
                    close(micfd); micfd = -1; drained = true; drained_at = now_ms(); break;
                }
                if (first_pcm < 0) first_pcm = now_ms()-started;
                if (stream->audio_len+(size_t)n > audio_limit) {
                    error = gemini ? "recording too large" : "audio queue exceeded 12 seconds";
                    goto cleanup;
                }
                memcpy(stream->audio+audio_offset+stream->audio_len, data, (size_t)n);
                stream->audio_len += (size_t)n; stream->total += (size_t)n;
            }
        }
        if (stopping && !drained && now-stopped >= 250) {
            if (micfd >= 0) { close(micfd); micfd = -1; }
            if (mic > 0) kill(mic, SIGKILL);
            drained = true; drained_at = now_ms();
        }
        if (gemini && drained && !added) {
            if (!stream->audio_len || stream->audio_len % 2) { error = "no or invalid microphone PCM"; goto cleanup; }
            stream->commit_time = now_ms();
            stream->outgoing = recording_request(config, stream);
            if (!stream->outgoing || curl_easy_setopt(curl, CURLOPT_POSTFIELDS, stream->outgoing) != CURLE_OK ||
                curl_multi_add_handle(multi, curl) != CURLM_OK) goto cleanup;
            added = true;
            continue; // Check for cancellation during encoding before starting the upload.
        }
        if (added && !connected) {
            int running = 0, remaining;
            if (curl_multi_perform(multi, &running) != CURLM_OK) goto cleanup;
            CURLMsg *msg;
            while ((msg = curl_multi_info_read(multi, &remaining))) {
                if (msg->msg == CURLMSG_DONE) {
                    if (gemini) {
                        long status = 0;
                        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
                        if (msg->data.result != CURLE_OK || status != 200) {
                            error = msg->data.result == CURLE_OPERATION_TIMEDOUT ? "transcription upload timed out" : "Gemini transcription failed";
                            goto cleanup;
                        }
                        json_object *response = parse_response(stream);
                        if (response) text = gemini_transcript(response);
                        json_object_put(response);
                        if (!text) { error = "invalid Gemini transcription response"; goto cleanup; }
                        break;
                    }
                    if (msg->data.result != CURLE_OK) { error = "WebSocket connection failed"; goto cleanup; }
                    connected = true;
                    curl_easy_getinfo(curl, CURLINFO_ACTIVESOCKET, &network);
                }
            }
        }
        if (connected) {
            int received = receive(curl, stream, &text);
            if (received < 0) { error = "transcription service disconnected or sent an invalid/error response"; goto cleanup; }
            if (stream->ready && ready_at < 0) ready_at = now_ms()-started;
        }
        if (text) {
            double transcript_at = now_ms();
            if (config->fillers) remove_fillers(text);
            format_transcript(text, config->punctuation);
            if (!transcript_blank(text)) {
                if (print_only) puts(text);
                else {
                    if (insert_text(text)) { error = "text insertion failed"; goto cleanup; }
                    fprintf(stderr, "[voxa-c] inserted %zu UTF-8 bytes\n", strlen(text));
                    if (config->compare && comparison_append(config, text, ready_at, transcript_at-stopped, stream->total))
                        fprintf(stderr, "[voxa-c] cannot save comparison\n");
                }
            } else fprintf(stderr, "[voxa-c] empty transcript; nothing pasted\n");
            fprintf(stderr, "[voxa-c] timing first_pcm_ms=%.2f session_ready_ms=%.2f drain_ms=%.2f commit_to_transcript_ms=%.2f stop_to_transcript_ms=%.2f typing_ms=%.2f stop_to_done_ms=%.2f audio_bytes=%zu\n",
                    first_pcm, ready_at, drained_at-stopped, transcript_at-stream->commit_time,
                    transcript_at-stopped, now_ms()-transcript_at, now_ms()-stopped, stream->total);
            result = transcript_blank(text) ? 2 : 0; goto cleanup;
        }
        if (connected) {
            if (stream->ready && !stream->outgoing && !stream->commit_sent) {
                if (stream->audio_len >= FRAME*2) {
                    if (queue_frame(stream, FRAME, false)) goto cleanup;
                } else if (stopping && drained) {
                    if (!stream->audio_len || stream->audio_len % 2) { error = "no or invalid microphone PCM"; goto cleanup; }
                    if (queue_frame(stream, stream->audio_len, true)) goto cleanup;
                }
            }
            if (send_pending(curl, stream)) { error = "WebSocket send failed"; goto cleanup; }
        }
        if (!connected) {
            struct curl_waitfd extra[2] = {{control, CURL_WAIT_POLLIN, 0}, {micfd, CURL_WAIT_POLLIN, 0}};
            int numfds;
            if (curl_multi_poll(multi, extra, micfd >= 0 ? 2 : 1, 10, &numfds) != CURLM_OK) goto cleanup;
        } else {
            // Don't sleep while queued audio can immediately be framed and sent.
            if (stream->ready && !stream->outgoing && !stream->commit_sent &&
                (stream->audio_len >= FRAME*2 || (stopping && drained))) continue;
            struct pollfd fds[] = {{control, POLLIN, 0}, {micfd, POLLIN, 0},
                {(int)network, (short)(POLLIN | (stream->outgoing ? POLLOUT : 0)), 0}};
            poll(fds, 3, 10);
        }
    }
    error = "session cancelled"; abandoned = true;
cleanup:
    microphone_cleanup(mic, micfd);
    // A late failure must not lose the segments already transcribed.
    if (!gemini && result == 1 && !abandoned && !text && stream && stream->transcript) {
        text = stream->transcript; stream->transcript = NULL;
        if (config->fillers) remove_fillers(text);
        format_transcript(text, config->punctuation);
        if (print_only) puts(text);
        else if (!transcript_blank(text) && !insert_text(text)) fprintf(stderr, "[voxa-c] inserted partial transcript\n");
    }
    if (result == 1) fprintf(stderr, "[voxa-c] %s\n", error);
    if (added) curl_multi_remove_handle(multi, curl);
    if (curl) curl_easy_cleanup(curl);
    if (multi) curl_multi_cleanup(multi);
    curl_slist_free_all(headers);
    free(url); free(text);
    if (stream) { free(stream->outgoing); free(stream->transcript); free(stream); }
    return result;
}
