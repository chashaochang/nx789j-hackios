#ifndef RW_NFC_CORE_H
#define RW_NFC_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define RW_NFC_SOCK_PATH "/var/run/redwood_nfc.sock"
#define RW_NFC_MAX_PAYLOAD 1024u

typedef struct {
    uint8_t  tnf;      /* 1=Well-Known, 2=Media, 3=AbsoluteURI, 4=External */
    uint8_t  type_len;
    uint8_t  type[32];
    uint8_t  id_len;
    uint8_t  id[32];
    uint32_t payload_len;
    uint8_t  payload[RW_NFC_MAX_PAYLOAD];
} rw_nfc_ndef_rec_t;

/*
 * Hard block Apple Pay / eSE / EMV / PPSE / Stockholm payment AIDs so CoreNFC bridge
 * stays strictly non-payment NDEF read/write.
 */
static inline bool
rw_nfc_is_blocked_payment_aid(const uint8_t *aid, size_t len)
{
    static const uint8_t k_ppse[]  = { 0x32, 0x50, 0x41, 0x59, 0x2E, 0x53, 0x59, 0x53 }; /* 2PAY.SYS */
    static const uint8_t k_pse[]   = { 0x31, 0x50, 0x41, 0x59, 0x2E, 0x53, 0x59, 0x53 }; /* 1PAY.SYS */
    static const uint8_t k_visa[]  = { 0xA0, 0x00, 0x00, 0x00, 0x03 };
    static const uint8_t k_mc[]    = { 0xA0, 0x00, 0x00, 0x00, 0x04 };
    static const uint8_t k_amex[]  = { 0xA0, 0x00, 0x00, 0x00, 0x25 };
    static const uint8_t k_up[]    = { 0xA0, 0x00, 0x00, 0x03, 0x33 };
    static const uint8_t k_apple[] = { 0xA0, 0x00, 0x00, 0x07, 0x47 };

    if (aid == NULL || len == 0u) {
        return false;
    }
    if (len >= sizeof(k_ppse) && memcmp(aid, k_ppse, sizeof(k_ppse)) == 0) return true;
    if (len >= sizeof(k_pse) && memcmp(aid, k_pse, sizeof(k_pse)) == 0) return true;
    if (len >= sizeof(k_visa) && memcmp(aid, k_visa, sizeof(k_visa)) == 0) return true;
    if (len >= sizeof(k_mc) && memcmp(aid, k_mc, sizeof(k_mc)) == 0) return true;
    if (len >= sizeof(k_amex) && memcmp(aid, k_amex, sizeof(k_amex)) == 0) return true;
    if (len >= sizeof(k_up) && memcmp(aid, k_up, sizeof(k_up)) == 0) return true;
    if (len >= sizeof(k_apple) && memcmp(aid, k_apple, sizeof(k_apple)) == 0) return true;
    return false;
}

static inline int
rw_nfc_json_get_str(const char *json, const char *key, char *out, size_t cap)
{
    if (json == NULL || key == NULL || out == NULL || cap == 0u) {
        return -1;
    }
    out[0] = '\0';
    char pat[64];
    int pn = snprintf(pat, sizeof(pat), "\"%s\":\"", key);
    if (pn <= 0 || (size_t)pn >= sizeof(pat)) {
        return -1;
    }
    const char *p = strstr(json, pat);
    if (p == NULL) {
        return -1;
    }
    p += pn;
    size_t w = 0u;
    while (*p != '\0' && *p != '"') {
        char c = *p++;
        if (c == '\\' && *p != '\0') {
            c = *p++;
        }
        if (w + 1u >= cap) {
            return -1;
        }
        out[w++] = c;
    }
    if (*p != '"') {
        return -1;
    }
    out[w] = '\0';
    return (int)w;
}

/*
 * Decode raw NDEF single-record message bytes (supports short/normal, optional ID, IL/SR flags).
 * Returns 0 on success, negative on malformed/truncated buffer.
 */
static inline int
rw_nfc_parse_ndef_record(const uint8_t *buf, size_t len, rw_nfc_ndef_rec_t *out)
{
    if (buf == NULL || out == NULL || len < 3u) {
        return -1;
    }
    memset(out, 0, sizeof(*out));
    uint8_t hdr = buf[0];
    bool sr = (hdr & 0x10u) != 0u;
    bool il = (hdr & 0x08u) != 0u;
    out->tnf = hdr & 0x07u;
    size_t pos = 1u;
    uint8_t tlen = buf[pos++];
    uint32_t plen = 0u;
    if (sr) {
        if (pos >= len) return -2;
        plen = buf[pos++];
    } else {
        if (pos + 4u > len) return -2;
        plen = ((uint32_t)buf[pos] << 24) | ((uint32_t)buf[pos + 1u] << 16) |
               ((uint32_t)buf[pos + 2u] << 8) | (uint32_t)buf[pos + 3u];
        pos += 4u;
    }
    uint8_t idlen = 0u;
    if (il) {
        if (pos >= len) return -2;
        idlen = buf[pos++];
    }
    if (tlen > sizeof(out->type) || idlen > sizeof(out->id) || plen > sizeof(out->payload)) {
        return -3;
    }
    if (pos + tlen + idlen + plen > len) {
        return -4;
    }
    if (tlen > 0u) {
        memcpy(out->type, buf + pos, tlen);
        pos += tlen;
    }
    if (idlen > 0u) {
        memcpy(out->id, buf + pos, idlen);
        pos += idlen;
    }
    if (plen > 0u) {
        memcpy(out->payload, buf + pos, plen);
    }
    out->type_len = tlen;
    out->id_len = idlen;
    out->payload_len = plen;
    return 0;
}

static inline int
rw_nfc_json_tag_to_ndef(const char *json, rw_nfc_ndef_rec_t *out)
{
    if (json == NULL || out == NULL) {
        return -1;
    }
    memset(out, 0, sizeof(*out));
    const char *ndef_obj = strstr(json, "\"ndef\"");
    const char *scan = ndef_obj != NULL ? ndef_obj : json;
    char kind[32];
    char val[512];
    if (rw_nfc_json_get_str(scan, "type", kind, sizeof(kind)) <= 0 &&
        rw_nfc_json_get_str(scan, "ndef_type", kind, sizeof(kind)) <= 0) {
        return -2;
    }
    if (rw_nfc_json_get_str(scan, "text", val, sizeof(val)) <= 0 &&
        rw_nfc_json_get_str(scan, "ndef_value", val, sizeof(val)) <= 0 &&
        rw_nfc_json_get_str(scan, "value", val, sizeof(val)) <= 0 &&
        rw_nfc_json_get_str(scan, "uri", val, sizeof(val)) <= 0) {
        return -3;
    }
    size_t vlen = strlen(val);
    if (strcmp(kind, "uri") == 0 || strcmp(kind, "URI") == 0 || strcmp(kind, "U") == 0) {
        out->tnf = 1u;
        out->type_len = 1u;
        out->type[0] = 'U';
        if (vlen + 1u > sizeof(out->payload)) return -4;
        out->payload[0] = 0x00u; /* full URI, no prefix compression */
        memcpy(out->payload + 1u, val, vlen);
        out->payload_len = (uint32_t)(vlen + 1u);
        return 0;
    }
    if (strcmp(kind, "text") == 0 || strcmp(kind, "TEXT") == 0 || strcmp(kind, "T") == 0) {
        out->tnf = 1u;
        out->type_len = 1u;
        out->type[0] = 'T';
        if (vlen + 3u > sizeof(out->payload)) return -4;
        out->payload[0] = 0x02u; /* UTF-8, lang="en" */
        out->payload[1] = 'e';
        out->payload[2] = 'n';
        memcpy(out->payload + 3u, val, vlen);
        out->payload_len = (uint32_t)(vlen + 3u);
        return 0;
    }
    return -5;
}

#endif /* RW_NFC_CORE_H */
