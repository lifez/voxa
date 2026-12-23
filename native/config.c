#include "voxa.h"
#include <ctype.h>
#include <fcntl.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int config_path(char *out, size_t size, const char *file) {
    const char *xdg = getenv("XDG_CONFIG_HOME"), *home = getenv("HOME");
    int n;
    if (xdg && *xdg) n = snprintf(out, size, "%s/voxa/%s", xdg, file);
    else if (home) n = snprintf(out, size, "%s/.config/voxa/%s", home, file);
    else return -1;
    return n < 0 || (size_t)n >= size ? -1 : 0;
}
static bool string_ok(json_object *v) {
    return json_object_is_type(v, json_type_string) &&
        strlen(json_object_get_string(v)) == (size_t)json_object_get_string_len(v);
}
const char *provider_key_name(Provider provider) {
    return provider == PROVIDER_GEMINI ? "GEMINI_API_KEY" : "ELEVENLABS_API_KEY";
}
const char *provider_label(Provider provider) {
    return provider == PROVIDER_GEMINI ? "Gemini" : "ElevenLabs";
}
int config_key(Config *c, unsigned index) {
    char input[4096] = "", path[4096], prefix[64];
    snprintf(prefix, sizeof(prefix), "%s=", provider_key_name(c->provider));
    const char *env = getenv(provider_key_name(c->provider));
    if (env && *env) {
        if (strlen(env) >= sizeof(input)) return -1;
        strcpy(input, env);
    } else {
        if (config_path(path, sizeof(path), "env")) return -1;
        FILE *f = fopen(path, "r");
        if (!f) return -1;
        char line[8192];
        while (fgets(line, sizeof(line), f)) {
            if (strncmp(line, prefix, strlen(prefix))) continue;
            char *value = line + strlen(prefix);
            value[strcspn(value, "\r\n")] = 0;
            size_t n = strlen(value);
            if (n >= 2 && (value[0] == '\'' || value[0] == '"') && value[n-1] == value[0]) {
                value[n-1] = 0; value++; n -= 2;
            }
            if (n >= sizeof(input)) { fclose(f); return -1; }
            strcpy(input, value); break;
        }
        fclose(f);
    }
    char *keys[5], *cursor = input, *part;
    unsigned count = 0;
    while ((part = strsep(&cursor, ","))) {
        while (isspace((unsigned char)*part)) part++;
        size_t n = strlen(part);
        while (n && isspace((unsigned char)part[n-1])) part[--n] = 0;
        if (!n || count == 5) return -1;
        for (size_t i = 0; i < n; i++) {
            unsigned char ch = (unsigned char)part[i];
            if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
                  (ch >= '0' && ch <= '9') || strchr("._~-", ch))) return -1;
        }
        keys[count++] = part;
    }
    if (!count) return -1;
    strcpy(c->key, keys[index % count]);
    return 0;
}
int config_load(Config *c, unsigned key_index) {
    if (config_read(c)) return -1;
    if (config_key(c, key_index)) { config_free(c); return -1; }
    return 0;
}
int config_load_recording(Config *c, unsigned recording) {
    if (config_read(c)) return -1;
    if (c->compare) {
        c->provider = recording % 2 ? PROVIDER_GEMINI : PROVIDER_ELEVENLABS;
        recording /= 2;
    }
    if (config_key(c, recording)) { config_free(c); return -1; }
    return 0;
}
// One line per dictation; shared/Comparison.swift reads it.
int comparison_append(const Config *c, const char *text, double ready_ms, double wait_ms, size_t audio_bytes) {
    char path[4096], id[64];
    if (config_path(path, sizeof(path), "comparisons.jsonl")) return -1;
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    snprintf(id, sizeof(id), "%lld-%ld-%d", (long long)now.tv_sec, now.tv_nsec, (int)getpid());
    json_object *entry = json_object_new_object();
    json_object_object_add(entry, "id", json_object_new_string(id));
    json_object_object_add(entry, "date", json_object_new_double((double)now.tv_sec));
    json_object_object_add(entry, "provider", json_object_new_string(c->provider == PROVIDER_GEMINI ? "gemini" : "elevenlabs"));
    json_object_object_add(entry, "text", json_object_new_string(text));
    json_object_object_add(entry, "ready", json_object_new_double(ready_ms/1000));
    json_object_object_add(entry, "wait", json_object_new_double(wait_ms/1000));
    json_object_object_add(entry, "audio", json_object_new_double((double)audio_bytes/32000));
    char *line = NULL;
    int n = asprintf(&line, "%s\n", json_object_to_json_string_ext(entry, JSON_C_TO_STRING_PLAIN));
    json_object_put(entry);
    if (n < 0) return -1;
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    bool ok = fd >= 0 && write(fd, line, (size_t)n) == n;
    if (fd >= 0) close(fd);
    free(line);
    return ok ? 0 : -1;
}
int config_read(Config *c) {
    memset(c, 0, sizeof(*c));
    char path[4096];
    if (config_path(path, sizeof(path), "config.json")) return -1;
    FILE *f = fopen(path, "rb");
    json_object *user = NULL;
    if (f) {
        char data[65537];
        size_t n = fread(data, 1, sizeof(data)-1, f);
        bool bad = ferror(f) || !feof(f);
        fclose(f);
        if (bad) return -1;
        data[n] = 0;
        struct json_tokener *tok = json_tokener_new();
        if (!tok) return -1;
        json_tokener_set_flags(tok, JSON_TOKENER_STRICT | JSON_TOKENER_VALIDATE_UTF8);
        user = json_tokener_parse_ex(tok, data, (int)n + 1);
        bool parsed = json_tokener_get_error(tok) == json_tokener_success;
        size_t end = json_tokener_get_parse_end(tok);
        while (end < n && isspace((unsigned char)data[end])) end++;
        json_tokener_free(tok);
        if (!parsed || end < n || !json_object_is_type(user, json_type_object)) {
            if (user) json_object_put(user);
            return -1;
        }
    } else if (errno != ENOENT) return -1;
    c->json = json_tokener_parse("{\"language\":\"th\",\"secondaryLanguages\":[\"en\"],\"audioDevice\":\"default\",\"keyterms\":[],\"debug\":false,\"pasteCommand\":\"wtype\",\"stopPunctuation\":false,\"removeFillers\":true,\"provider\":\"elevenlabs\",\"compareProviders\":false}");
    if (!c->json) { if (user) json_object_put(user); return -1; }
    if (user) {
        json_object_object_foreach(user, name, value) {
            json_object *old;
            if (!json_object_object_get_ex(c->json, name, &old)) { json_object_put(user); goto invalid; }
            json_object_object_add(c->json, name, json_object_get(value));
        }
        json_object_put(user);
    }
    json_object *v = json_object_object_get(c->json, "provider");
    if (!string_ok(v)) goto invalid;
    if (!strcmp(json_object_get_string(v), "gemini")) c->provider = PROVIDER_GEMINI;
    else if (strcmp(json_object_get_string(v), "elevenlabs")) goto invalid;
    v = json_object_object_get(c->json, "language");
    if (v) {
        if (!string_ok(v)) goto invalid;
        const char *s = json_object_get_string(v);
        size_t n = strlen(s);
        if (n < 2 || n > 3) goto invalid;
        for (size_t i = 0; i < n; i++) if (s[i] < 'a' || s[i] > 'z') goto invalid;
    }
    const char *arrays[] = {"secondaryLanguages", "keyterms"};
    for (size_t i = 0; i < 2; i++) {
        v = json_object_object_get(c->json, arrays[i]);
        if (!json_object_is_type(v, json_type_array)) goto invalid;
        for (size_t j = 0; j < json_object_array_length(v); j++)
            if (!string_ok(json_object_array_get_idx(v, j))) goto invalid;
    }
    if (keyterms_error(json_object_object_get(c->json, "keyterms"))) goto invalid;
    v = json_object_object_get(c->json, "audioDevice");
    if (!string_ok(v) || !*json_object_get_string(v)) goto invalid;
    c->device = json_object_get_string(v);
    if (!json_object_is_type(json_object_object_get(c->json, "debug"), json_type_boolean) ||
        !json_object_is_type(json_object_object_get(c->json, "stopPunctuation"), json_type_boolean) ||
        !json_object_is_type(json_object_object_get(c->json, "compareProviders"), json_type_boolean) ||
        !json_object_is_type(json_object_object_get(c->json, "removeFillers"), json_type_boolean)) goto invalid;
    v = json_object_object_get(c->json, "pasteCommand");
    if (!string_ok(v) || strcmp(json_object_get_string(v), "wtype")) goto invalid;
    c->punctuation = json_object_get_boolean(json_object_object_get(c->json, "stopPunctuation"));
    c->compare = json_object_get_boolean(json_object_object_get(c->json, "compareProviders"));
    c->fillers = json_object_get_boolean(json_object_object_get(c->json, "removeFillers"));
    return 0;
invalid:
    config_free(c);
    return -1;
}
void config_free(Config *c) {
    if (c->json) json_object_put(c->json);
    secure_clear(c->key, sizeof(c->key));
    memset(c, 0, sizeof(*c));
}
static int query_add(CURL *curl, char **url, const char *name, const char *value) {
    char *escaped = curl_easy_escape(curl, value, 0), *next = NULL;
    if (!escaped) return -1;
    int n = asprintf(&next, "%s&%s=%s", *url, name, escaped);
    curl_free(escaped);
    if (n < 0) return -1;
    free(*url); *url = next;
    return 0;
}
// The API key travels in a header, never in the URL.
static char *gemini_url(void) {
    return strdup("wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent");
}
char *transcription_url(CURL *curl, Config *c) {
    if (c->provider == PROVIDER_GEMINI) return gemini_url();
    char *url = strdup("wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v2_realtime&audio_format=pcm_16000&commit_strategy=manual");
    if (!url) return NULL;
    json_object *language = json_object_object_get(c->json, "language");
    if (language && query_add(curl, &url, "language_code", json_object_get_string(language))) goto fail;
    const char *fields[] = {"secondaryLanguages", "keyterms"}, *params[] = {"secondary_languages", "keyterms"};
    for (size_t i = 0; i < 2; i++) {
        json_object *array = json_object_object_get(c->json, fields[i]);
        for (size_t j = 0; j < json_object_array_length(array); j++)
            if (query_add(curl, &url, params[i], json_object_get_string(json_object_array_get_idx(array, j)))) goto fail;
    }
    if (c->fillers && query_add(curl, &url, "no_verbatim", "true")) goto fail;
    return url;
fail:
    free(url); return NULL;
}
// Push-to-talk: manual activity bounds one turn, so turnComplete marks the final transcript.
// SMART mode is Gemini's counterpart of Scribe's no_verbatim: it drops fillers and self-corrections.
char *gemini_setup(Config *c) {
    json_object *languages = json_object_new_array(), *vocabulary = json_object_new_array();
    json_object *language = json_object_object_get(c->json, "language");
    if (language) {
        json_object_array_add(languages, json_object_new_string(json_object_get_string(language)));
        json_object *secondary = json_object_object_get(c->json, "secondaryLanguages");
        for (size_t i = 0; i < json_object_array_length(secondary); i++)
            json_object_array_add(languages, json_object_get(json_object_array_get_idx(secondary, i)));
    }
    json_object *terms = json_object_object_get(c->json, "keyterms");
    for (size_t i = 0; i < json_object_array_length(terms); i++)
        json_object_array_add(vocabulary, json_object_get(json_object_array_get_idx(terms, i)));
    json_object *transcription = json_object_new_object();
    json_object_object_add(transcription, "languageCodes", languages);
    if (json_object_array_length(vocabulary)) json_object_object_add(transcription, "customVocabulary", vocabulary);
    else json_object_put(vocabulary);
    if (c->fillers) json_object_object_add(transcription, "mode", json_object_new_string("SMART"));
    json_object *modalities = json_object_new_array();
    json_object_array_add(modalities, json_object_new_string("TEXT"));
    json_object *generation = json_object_new_object();
    json_object_object_add(generation, "responseModalities", modalities);
    json_object *detection = json_object_new_object();
    json_object_object_add(detection, "disabled", json_object_new_boolean(true));
    json_object *input = json_object_new_object();
    json_object_object_add(input, "automaticActivityDetection", detection);
    json_object *setup = json_object_new_object();
    json_object_object_add(setup, "model", json_object_new_string("models/gemini-transcribe-live-1"));
    json_object_object_add(setup, "generationConfig", generation);
    json_object_object_add(setup, "realtimeInputConfig", input);
    json_object_object_add(setup, "inputAudioTranscription", transcription);
    json_object *message = json_object_new_object();
    json_object_object_add(message, "setup", setup);
    char *result = strdup(json_object_to_json_string_ext(message, JSON_C_TO_STRING_PLAIN | JSON_C_TO_STRING_NOSLASHESCAPE));
    json_object_put(message);
    return result;
}
// ECMAScript whitespace/line terminators used by String.trim and /\s/.
static size_t whitespace(const char *s) {
    unsigned char c = (unsigned char)*s;
    if (c == ' ' || (c >= 9 && c <= 13)) return 1;
    static const char *const unicode[] = {
        "\u00a0", "\u1680", "\u2000", "\u2001", "\u2002", "\u2003", "\u2004", "\u2005", "\u2006", "\u2007", "\u2008", "\u2009", "\u200a",
        "\u2028", "\u2029", "\u202f", "\u205f", "\u3000", "\ufeff"
    };
    for (size_t i = 0; i < sizeof(unicode)/sizeof(unicode[0]); i++) {
        size_t n = strlen(unicode[i]);
        if (!strncmp(s, unicode[i], n)) return n;
    }
    return 0;
}
void trim_whitespace(char *text) {
    char *start = text;
    while (*start && whitespace(start)) start += whitespace(start);
    size_t end = 0;
    for (size_t i = 0; start[i];) {
        size_t width = whitespace(start+i);
        if (width) i += width;
        else end = ++i;
    }
    memmove(text, start, end);
    text[end] = 0;
}
const char *keyterms_error(json_object *terms) {
    if (!json_object_is_type(terms, json_type_array)) return "Custom vocabulary must be a list.";
    size_t count = json_object_array_length(terms);
    if (count > 50) return "Use at most 50 custom words or phrases.";
    for (size_t i = 0; i < count; i++) {
        json_object *value = json_object_array_get_idx(terms, i);
        if (!string_ok(value)) return "Each custom word must be text without NUL characters.";
        const unsigned char *s = (const unsigned char *)json_object_get_string(value);
        if (transcript_blank((const char *)s)) return "Enter a nonempty word or phrase (not only whitespace).";
        size_t chars = 0;
        while (*s) {
            unsigned cp = *s++; unsigned more = 0, minimum = 0;
            if (cp >= 0xc2 && cp <= 0xdf) { cp &= 31; more = 1; minimum = 0x80; }
            else if (cp >= 0xe0 && cp <= 0xef) { cp &= 15; more = 2; minimum = 0x800; }
            else if (cp >= 0xf0 && cp <= 0xf4) { cp &= 7; more = 3; minimum = 0x10000; }
            else if (cp >= 0x80) return "Use valid UTF-8 text.";
            for (unsigned j = 0; j < more; j++) {
                if ((*s & 0xc0) != 0x80) return "Use valid UTF-8 text.";
                cp = (cp << 6) | (*s++ & 63);
            }
            if (cp < minimum || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return "Use valid UTF-8 text.";
            if (cp < 32 || (cp >= 0x7f && cp <= 0x9f)) return "Control characters are not allowed in custom words.";
            if (++chars > 20) return "Each custom word or phrase must be at most 20 Unicode characters.";
        }
        for (size_t j = 0; j < i; j++)
            if (!strcmp(json_object_get_string(value), json_object_get_string(json_object_array_get_idx(terms, j))))
                return "That exact word or phrase is already in the list.";
    }
    return NULL;
}
bool transcript_blank(const char *text) {
    while (*text) {
        size_t n = whitespace(text);
        if (!n) return false;
        text += n;
    }
    return true;
}
void format_transcript(char *text, bool punctuation) {
    if (punctuation) return;
    size_t end = strlen(text), n = 0;
    for (size_t i = 0; i < end;) {
        size_t width = whitespace(text+i);
        if (width) i += width;
        else n = ++i;
    }
    size_t remove = n && text[n-1] == '.' ? 1 : n >= 3 && !memcmp(text+n-3, "。", 3) ? 3 : 0;
    if (remove) memmove(text+n-remove, text+n, end-n+1);
}
// Hesitation sounds only; words with meaning (เออ, อ๋อ, อ่ะ, ah) are kept.
static const char *const fillers[] = {
    "อ่า", "อ้า", "เอ่อ", "อืม", "อื้ม", "อึม", "อึ้ม", "เอิ่ม",
    "um", "uh", "uhm", "erm", "hm"
};
static size_t utf8_width(const char *s) {
    unsigned char c = (unsigned char)*s;
    return c < 0x80 ? 1 : c >= 0xf0 ? 4 : c >= 0xe0 ? 3 : 2;
}
static bool same_char(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (tolower((unsigned char)a[i]) != tolower((unsigned char)b[i])) return false;
    return true;
}
// Each filler character may be stretched: อ่าาา, เอ่ออ, ummm.
static bool filler_word(const char *word, size_t n) {
    for (size_t f = 0; f < sizeof(fillers)/sizeof(fillers[0]); f++) {
        const char *p = fillers[f];
        size_t i = 0;
        while (*p && i < n) {
            size_t w = utf8_width(p);
            if (i+w > n || !same_char(word+i, p, w)) break;
            while (i+w <= n && same_char(word+i, p, w)) i += w;
            p += w;
        }
        if (!*p && i == n) return true;
    }
    return false;
}
static size_t trailing_punctuation(const char *word, size_t n) {
    size_t k = n;
    while (k) {
        if (strchr(",.?!;:", word[k-1])) k--;
        else if (k >= 3 && (!memcmp(word+k-3, "。", 3) || !memcmp(word+k-3, "、", 3) || !memcmp(word+k-3, "…", 3))) k -= 3;
        else break;
    }
    return n-k;
}
void remove_fillers(char *text) {
    size_t length = strlen(text), o = 0;
    char *out = malloc(length+1);
    if (!out) return;
    bool removed = false;
    for (size_t i = 0; i < length;) {
        size_t start = i;
        while (i < length && whitespace(text+i)) i += whitespace(text+i);
        size_t word = i;
        while (i < length && !whitespace(text+i)) i += utf8_width(text+i);
        size_t n = i-word, lead = 0;
        while (lead < n && strchr(",(\"'", text[word+lead])) lead++;
        size_t punct = trailing_punctuation(text+word+lead, n-lead), core = n-lead-punct;
        if (!core || !filler_word(text+word+lead, core)) {
            memcpy(out+o, text+start, i-start); o += i-start;
            continue;
        }
        removed = true;
        // Keep a sentence ending (uh. / um?) but drop the comma that set the filler off.
        const char *p = text+word+n-punct;
        bool ending = (punct == 1 && strchr(".?!", *p)) || (punct == 3 && !memcmp(p, "。", 3)) || memchr(p, '?', punct) || memchr(p, '!', punct);
        if (ending) {
            while (o && (isspace((unsigned char)out[o-1]) || out[o-1] == ',')) o--;
            memcpy(out+o, p, punct); o += punct;
        }
    }
    out[o] = 0;
    if (removed) { trim_whitespace(out); strcpy(text, out); }
    free(out);
}
