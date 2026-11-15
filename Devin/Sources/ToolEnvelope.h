#ifndef DEVIN_TOOL_ENVELOPE_H
#define DEVIN_TOOL_ENVELOPE_H
#include <stddef.h>
#include <string.h>
#include <ctype.h>

/* 0 = ordinary text, 1 = exact envelope, -1 = malformed reserved envelope.
 * Never search prose for JSON or treat generic JSON/code fences as calls. */
static int DVEnvelope(const char *text, size_t length, const char *marker,
                      size_t *offset, size_t *count) {
  size_t a = 0, b = length, m = strlen(marker);
  while (a < b && isspace((unsigned char)text[a])) a++;
  while (b > a && isspace((unsigned char)text[b - 1])) b--;
  int mentions = 0;
  for (size_t i = a; i + m <= b; i++) {
    if (!memcmp(text + i, marker, m)) { mentions = 1; break; }
  }
  if (b - a < 3 + m || memcmp(text + a, "```", 3) ||
      memcmp(text + a + 3, marker, m)) return mentions ? -1 : 0;
  size_t start = a + 3 + m;
  if (start < b && text[start] == '\r') start++;
  if (start >= b || text[start++] != '\n' || b < start + 4 ||
      memcmp(text + b - 3, "```", 3) || text[b - 4] != '\n') return -1;
  *offset = start; *count = b - 4 - start;
  return 1;
}

/* Foundation accepts some nonstandard JSON forms on some OS releases.
 * Check the actual bytes first, including numbers, escapes and nesting. */
typedef struct { const unsigned char *p, *end; unsigned depth; } DVJSONReader;
static void DVJSONSpace(DVJSONReader *r) {
  while (r->p < r->end && (*r->p == ' ' || *r->p == '\n' ||
         *r->p == '\r' || *r->p == '\t')) r->p++;
}
static int DVJSONString(DVJSONReader *r) {
  if (r->p == r->end || *r->p++ != '"') return 0;
  while (r->p < r->end) {
    unsigned char c = *r->p++;
    if (c == '"') return 1;
    if (c < 32) return 0;
    if (c == '\\') {
      if (r->p == r->end) return 0;
      c = *r->p++;
      if (c == 'u') {
        for (int i = 0; i < 4; i++) {
          if (r->p == r->end || !isxdigit(*r->p++)) return 0;
        }
      } else if (!strchr("\"\\/bfnrt", c) || !c) return 0;
    }
  }
  return 0;
}
static int DVJSONValue(DVJSONReader *r) {
  DVJSONSpace(r);
  if (r->p == r->end || ++r->depth > 128) return 0;
  unsigned char c = *r->p;
  if (c == '"') { if (!DVJSONString(r)) return 0; }
  else if (c == '{' || c == '[') {
    r->p++; DVJSONSpace(r);
    unsigned char close = c == '{' ? '}' : ']';
    if (r->p < r->end && *r->p == close) r->p++;
    else for (;;) {
      if (c == '{') {
        if (!DVJSONString(r)) return 0;
        DVJSONSpace(r);
        if (r->p == r->end || *r->p++ != ':') return 0;
      }
      if (!DVJSONValue(r)) return 0;
      DVJSONSpace(r);
      if (r->p == r->end) return 0;
      if (*r->p == close) { r->p++; break; }
      if (*r->p++ != ',') return 0;
      DVJSONSpace(r);
    }
  } else if (c == 't' || c == 'f' || c == 'n') {
    const char *word = c == 't' ? "true" : c == 'f' ? "false" : "null";
    size_t n = strlen(word);
    if ((size_t)(r->end - r->p) < n || memcmp(r->p, word, n)) return 0;
    r->p += n;
  } else {
    if (*r->p == '-') r->p++;
    if (r->p == r->end) return 0;
    if (*r->p == '0') r->p++;
    else {
      if (*r->p < '1' || *r->p > '9') return 0;
      do { r->p++; } while (r->p < r->end && isdigit(*r->p));
    }
    if (r->p < r->end && *r->p == '.') {
      r->p++;
      if (r->p == r->end || !isdigit(*r->p)) return 0;
      do { r->p++; } while (r->p < r->end && isdigit(*r->p));
    }
    if (r->p < r->end && (*r->p == 'e' || *r->p == 'E')) {
      r->p++;
      if (r->p < r->end && (*r->p == '+' || *r->p == '-')) r->p++;
      if (r->p == r->end || !isdigit(*r->p)) return 0;
      do { r->p++; } while (r->p < r->end && isdigit(*r->p));
    }
  }
  r->depth--; return 1;
}
static int DVStrictJSON(const char *text, size_t length) {
  DVJSONReader r = {(const unsigned char *)text, (const unsigned char *)text + length, 0};
  if (!DVJSONValue(&r)) return 0;
  DVJSONSpace(&r); return r.p == r.end;
}
static int DVFunctionName(const char *name) {
  size_t n = strlen(name);
  if (!n || n > 64) return 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)name[i];
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || c == '_' || c == '-')) return 0;
  }
  return 1;
}
/* Shared by the Objective-C bridge and the host regression executable. */
static int DVToolPolicy(int none, int required, int calls, size_t count, int parallel) {
  if (!calls) return !required;
  return !none && count > 0 && (parallel || count == 1);
}
#endif
