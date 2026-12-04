/* Local harness: compiles the exact TS muxer logic from CarModeDLNA.m and
 * validates the produced stream (188-byte packets, CRC, CC, PCR, PES).
 * Build: gcc -O1 -o test_ts.exe test_ts.c
 */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define TS_PKT 188
#define PID_PAT 0x0000
#define PID_PMT 0x1000
#define PID_VID 0x1001

typedef int BOOL;
#define YES 1
#define NO 0

typedef struct {
    uint8_t ccPat, ccPmt, ccVid;
    int64_t lastPts;
    BOOL wroteTables;
} TSMux;

static uint8_t *ts_put_pat(uint8_t *p, uint8_t *cc) {
    uint8_t *q = p;
    *q++ = 0x47; *q++ = 0x40; *q++ = 0x00; *q++ = 0x10 | ((*cc)++ & 0x0F);
    *q++ = 0x00;
    uint8_t *sec = q;
    *q++ = 0x00; *q++ = 0xB0; *q++ = 0x0D;
    *q++ = 0x00; *q++ = 0x01; *q++ = 0xC1; *q++ = 0x00; *q++ = 0x00;
    *q++ = 0x00; *q++ = 0x01;
    *q++ = 0xE0 | (PID_PMT >> 8); *q++ = PID_PMT & 0xFF;
    uint32_t crc = 0xFFFFFFFF;
    for (uint8_t *s = sec; s < q; s++) {
        crc ^= *s;
        for (int i = 0; i < 8; i++) crc = (crc >> 1) ^ (0xEDB88320 & (uint32_t)(-(int32_t)(crc & 1)));
    }
    crc ^= 0xFFFFFFFF;
    *q++ = (crc >> 24) & 0xFF; *q++ = (crc >> 16) & 0xFF;
    *q++ = (crc >> 8) & 0xFF;  *q++ = crc & 0xFF;
    while (q < p + TS_PKT) *q++ = 0xFF;
    return p + TS_PKT;
}

static uint8_t *ts_put_pmt(uint8_t *p, uint8_t *cc) {
    uint8_t *q = p;
    *q++ = 0x47; *q++ = 0x40 | ((PID_PMT >> 8) & 0x1F); *q++ = PID_PMT & 0xFF;
    *q++ = 0x10 | ((*cc)++ & 0x0F);
    *q++ = 0x00;
    uint8_t *sec = q;
    *q++ = 0x02; *q++ = 0xB0; *q++ = 0x12;
    *q++ = 0x00; *q++ = 0x01; *q++ = 0xC1; *q++ = 0x00; *q++ = 0x00;
    *q++ = 0xE0 | (PID_VID >> 8); *q++ = PID_VID & 0xFF;
    *q++ = 0xF0; *q++ = 0x00;
    *q++ = 0x1B;
    *q++ = 0xE0 | (PID_VID >> 8); *q++ = PID_VID & 0xFF;
    *q++ = 0xF0; *q++ = 0x00;
    uint32_t crc = 0xFFFFFFFF;
    for (uint8_t *s = sec; s < q; s++) {
        crc ^= *s;
        for (int i = 0; i < 8; i++) crc = (crc >> 1) ^ (0xEDB88320 & (uint32_t)(-(int32_t)(crc & 1)));
    }
    crc ^= 0xFFFFFFFF;
    *q++ = (crc >> 24) & 0xFF; *q++ = (crc >> 16) & 0xFF;
    *q++ = (crc >> 8) & 0xFF;  *q++ = crc & 0xFF;
    while (q < p + TS_PKT) *q++ = 0xFF;
    return p + TS_PKT;
}

static void ts_write_pcr(uint8_t *af, int64_t pcr90) {
    af[0] = 0x10;
    uint64_t base = (uint64_t)pcr90 & 0x1FFFFFFFFULL;
    af[1] = (uint8_t)(base >> 25);
    af[2] = (uint8_t)(base >> 17);
    af[3] = (uint8_t)(base >> 9);
    af[4] = (uint8_t)(base >> 1);
    af[5] = (uint8_t)(((base & 1) << 7) | 0x7E);
    af[6] = 0x00;
}

static void ts_feed(TSMux *m, uint8_t *out, size_t *outLen, const uint8_t *au, size_t len,
                    int64_t pts90, BOOL keyframe) {
    size_t o = *outLen;
    if (!m->wroteTables || keyframe) {
        uint8_t buf[TS_PKT * 2];
        ts_put_pat(buf, &m->ccPat);
        ts_put_pmt(buf + TS_PKT, &m->ccPmt);
        memcpy(out + o, buf, TS_PKT * 2);
        o += TS_PKT * 2;
        m->wroteTables = YES;
    }
    uint8_t pes[14];
    size_t hdr = 0;
    pes[hdr++] = 0x00; pes[hdr++] = 0x00; pes[hdr++] = 0x01; pes[hdr++] = 0xE0;
    pes[hdr++] = 0x00; pes[hdr++] = 0x00;
    pes[hdr++] = 0x80; pes[hdr++] = 0x80; pes[hdr++] = 0x05;
    uint64_t p = (uint64_t)pts90 & 0x1FFFFFFFFULL;
    pes[hdr++] = (uint8_t)(0x21 | ((p >> 29) & 0x0E));
    pes[hdr++] = (uint8_t)((p >> 22) & 0xFF);
    pes[hdr++] = (uint8_t)(0x01 | ((p >> 14) & 0xFE));
    pes[hdr++] = (uint8_t)((p >> 7) & 0xFF);
    pes[hdr++] = (uint8_t)(0x01 | ((p << 1) & 0xFE));

    size_t total = hdr + len, sent = 0;
    BOOL first = YES;
    while (sent < total) {
        uint8_t pkt[TS_PKT];
        memset(pkt, 0xFF, TS_PKT);
        pkt[0] = 0x47;
        pkt[1] = (uint8_t)((first ? 0x40 : 0x00) | ((PID_VID >> 8) & 0x1F));
        pkt[2] = (uint8_t)(PID_VID & 0xFF);
        size_t rem = total - sent;
        BOOL needPcr = first;
        size_t afLen = 0;
        BOOL hasAF = NO;
        if (needPcr) { afLen = 7; hasAF = YES; }
        else if (rem <= 183) { afLen = 183 - rem; hasAF = YES; }
        pkt[3] = (uint8_t)(((hasAF ? 0x30 : 0x10)) | (m->ccVid & 0x0F));
        m->ccVid = (m->ccVid + 1) & 0x0F;
        size_t pos = 4;
        if (hasAF) {
            pkt[pos++] = (uint8_t)afLen;
            if (needPcr) {
                uint8_t pcr[7];
                ts_write_pcr(pcr, pts90 * 300);
                memcpy(&pkt[pos], pcr, 7);
                pos += 7;
            } else if (afLen > 0) {
                pkt[pos++] = 0x00;
                for (size_t k = 1; k < afLen; k++) pkt[pos++] = 0xFF;
            }
        }
        size_t cap = TS_PKT - pos;
        size_t take = rem < cap ? rem : cap;
        for (size_t i = 0; i < take; i++) {
            size_t src = sent + i;
            pkt[pos + i] = src < hdr ? pes[src] : au[src - hdr];
        }
        sent += take;
        memcpy(out + o, pkt, TS_PKT);
        o += TS_PKT;
        first = NO;
    }
    m->lastPts = pts90;
    *outLen = o;
}

static uint32_t crc32_mpeg(const uint8_t *p, size_t n) {
    uint32_t crc = 0xFFFFFFFF;
    for (size_t i = 0; i < n; i++) {
        crc ^= p[i];
        for (int b = 0; b < 8; b++) crc = (crc >> 1) ^ (0xEDB88320 & (uint32_t)(-(int32_t)(crc & 1)));
    }
    return crc ^ 0xFFFFFFFF;
}

static int failures = 0;
#define CHECK(cond, msg) do { if (!(cond)) { printf("  FAIL: %s\n", msg); failures++; } } while (0)

int main(void) {
    static uint8_t out[1 << 20];
    size_t outLen = 0;
    TSMux m;
    memset(&m, 0, sizeof(m));

    /* frame 0: keyframe, 4512-byte AU; frame 1: 940; frame 2: 30000 (multi-packet) */
    static uint8_t au0[4512], au1[940], au2[30000];
    memset(au0, 0xAB, sizeof(au0));
    memset(au1, 0xCD, sizeof(au1));
    memset(au2, 0xEF, sizeof(au2));
    static const uint8_t sc[4] = {0, 0, 0, 1};
    memcpy(au0, sc, 4); au0[4] = 0x67;
    memcpy(au0 + 100, sc, 4); au0[104] = 0x65;   /* IDR */
    memcpy(au1, sc, 4); au1[4] = 0x41;
    memcpy(au2, sc, 4); au2[4] = 0x41;

    ts_feed(&m, out, &outLen, au0, sizeof(au0), 0, YES);
    ts_feed(&m, out, &outLen, au1, sizeof(au1), 3000, NO);
    ts_feed(&m, out, &outLen, au2, sizeof(au2), 6000, NO);
    /* a mid-stream keyframe must re-emit the tables */
    ts_feed(&m, out, &outLen, au1, sizeof(au1), 9000, YES);

    printf("[*] total bytes=%zu packets=%zu\n", outLen, outLen / TS_PKT);
    CHECK(outLen % TS_PKT == 0, "188-byte alignment");

    int pat = 0, pmt = 0, vid = 0;
    int ccLast[8192];
    for (int i = 0; i < 8192; i++) ccLast[i] = -1;
    int ccErrors = 0;
    int pcrCount = 0, pusiCount = 0;
    for (size_t off = 0; off + TS_PKT <= outLen; off += TS_PKT) {
        const uint8_t *pkt = out + off;
        CHECK(pkt[0] == 0x47, "sync byte");
        int pid = ((pkt[1] & 0x1F) << 8) | pkt[2];
        int pusi = (pkt[1] & 0x40) != 0;
        int afc = (pkt[3] >> 4) & 0x3;
        int cc = pkt[3] & 0x0F;
        if (ccLast[pid] >= 0) {
            int expect = (afc & 0x1) ? (ccLast[pid] + 1) & 0x0F : ccLast[pid];
            if (cc != expect) ccErrors++;
        }
        ccLast[pid] = cc;
        if (pid == PID_PAT) pat++;
        else if (pid == PID_PMT) pmt++;
        else if (pid == PID_VID) {
            vid++;
            if (pusi) pusiCount++;
            if (afc & 0x2) {
                int afLen = pkt[4];
                if (afLen >= 7 && (pkt[5] & 0x10)) pcrCount++;
            }
        }
    }
    printf("[*] PAT=%d PMT=%d VIDEO=%d PUSI=%d PCR=%d\n", pat, pmt, vid, pusiCount, pcrCount);
    CHECK(ccErrors == 0, "continuity counters");
    CHECK(pat == 2, "PAT emitted on first frame and on the mid-stream keyframe");
    CHECK(pmt == 2, "PMT emitted on first frame and on the mid-stream keyframe");
    CHECK(pusiCount == 4, "one PES start per access unit");
    CHECK(pcrCount == 4, "PCR on the first packet of each AU");

    /* PAT / PMT section CRC (both are written with afc=0b01, pointer_field at pkt[4]) */
    int crcChecked = 0;
    for (size_t off = 0; off + TS_PKT <= outLen; off += TS_PKT) {
        const uint8_t *pkt = out + off;
        int pid = ((pkt[1] & 0x1F) << 8) | pkt[2];
        if (pid != PID_PAT && pid != PID_PMT) continue;
        int afc = (pkt[3] >> 4) & 0x3;
        if (afc & 0x2) continue;             /* these tables carry no adaptation field */
        int ptr = pkt[4];
        const uint8_t *sec = pkt + 5 + ptr;
        int secLen = ((sec[1] & 0x0F) << 8) | sec[2];
        size_t total = 3 + (size_t)secLen;
        if (5 + (size_t)ptr + total > TS_PKT) {
            printf("  FAIL: section overruns packet pid=%#x total=%zu\n", pid, total);
            failures++;
            continue;
        }
        uint32_t crc = crc32_mpeg(sec, total - 4);
        uint32_t got = ((uint32_t)sec[total - 4] << 24) | ((uint32_t)sec[total - 3] << 16) |
                       ((uint32_t)sec[total - 2] << 8) | sec[total - 1];
        if (crc != got) {
            printf("  FAIL: CRC pid=%#x got=%08x want=%08x\n", pid, got, crc);
            failures++;
        }
        crcChecked++;
    }
    CHECK(crcChecked == 4, "PAT+PMT sections CRC-verified");

    /* PES header sanity on first video packet */
    for (size_t off = 0; off + TS_PKT <= outLen; off += TS_PKT) {
        const uint8_t *pkt = out + off;
        int pid = ((pkt[1] & 0x1F) << 8) | pkt[2];
        if (pid != PID_VID || !(pkt[1] & 0x40)) continue;
        int afc = (pkt[3] >> 4) & 0x3;
        int afLen = (afc & 0x2) ? pkt[4] : 0;
        const uint8_t *pl = pkt + 4 + (afc & 0x2 ? 1 + afLen : 0);
        CHECK(pl[0] == 0x00 && pl[1] == 0x00 && pl[2] == 0x01 && pl[3] == 0xE0,
              "PES start code 000001E0");
        CHECK(pl[4] == 0x00 && pl[5] == 0x00, "PES_packet_length zero (unbounded video)");
        CHECK(pl[7] == 0x80, "PTS only flags");
        CHECK(pl[8] == 0x05, "PES header data length 5");
        break;
    }

    if (failures == 0) printf("[+] all C-side TS checks passed\n");
    else printf("[-] %d failure(s)\n", failures);
    return failures ? 1 : 0;
}
