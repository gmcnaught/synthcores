// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y1: runs the pipeline timing model (ref/sh2_pipe_model.h) over a reference trace
// (y0trace's I and W lines) and prints the trace again with the cycle fields replaced by the
// model's: an I line's by its retire cycle, a W line's by the cycle of the write.
//
//   sh2_pipe_run <decode table> <image> <reference trace>
#include "../ref/sh2_pipe_model.h"
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>

int main(int argc, char **argv)
{
    if (argc < 4) { std::fprintf(stderr, "usage: sh2_pipe_run <table> <image> <trace>\n"); return 2; }
    sh2pipe::decode_table dt;
    std::string err;
    if (!dt.load(argv[1], err)) { std::fprintf(stderr, "%s\n", err.c_str()); return 1; }
    std::vector<uint8_t> rom(0x400000, 0);
    {
        std::FILE *f = std::fopen(argv[2], "rb");
        if (!f) return 1;
        if (std::fread(rom.data(), 1, rom.size(), f) == 0) return 1;
        std::fclose(f);
    }
    std::vector<sh2pipe::record> recs;
    std::vector<std::string> ilines;
    std::vector<std::vector<std::string>> wlines;   // W lines before each I line
    std::vector<std::string> pending;
    std::ifstream in(argv[3]);
    std::string line;
    bool t = false;
    while (std::getline(in, line)) {
        if (line.rfind("W ", 0) == 0) { pending.push_back(line); continue; }
        if (line.rfind("I ", 0) != 0) continue;
        std::istringstream ss(line);
        std::string k, pc, op;
        ss >> k >> pc >> op;
        std::vector<std::string> f;
        for (std::string x; ss >> x;) f.push_back(x);
        recs.push_back({uint32_t(std::stoul(pc, nullptr, 16)), uint16_t(std::stoul(op, nullptr, 16)), t});
        t = std::stoul(f[16], nullptr, 16) & 1;
        ilines.push_back(line);
        wlines.push_back(pending);
        pending.clear();
    }
    // The test programs end in BRA $ (AFFE) with a NOP in its slot: continue that loop so the
    // model can run the last instructions to their retire point
    const size_t nrec = recs.size();
    if (nrec && recs.back().op == 0xAFFE)
        for (int i = 0; i < 16; i++)
            recs.push_back({i & 1 ? recs[nrec - 1].pc : recs[nrec - 1].pc + 2, uint16_t(i & 1 ? 0xAFFE : 0x0009), t});
    std::vector<uint64_t> retire(recs.size() + 1, 0);
    std::map<uint64_t, std::vector<uint64_t>> wcyc;
    sh2pipe::model m(dt);
    m.fetch = [&](uint32_t a) -> uint32_t {
        a &= ~3u;
        if (a + 3 >= rom.size()) return 0;
        return uint32_t(rom[a]) << 24 | uint32_t(rom[a + 1]) << 16 | uint32_t(rom[a + 2]) << 8 | rom[a + 3];
    };
    m.rec = [&](uint64_t k) -> const sh2pipe::record * { return k >= 1 && k <= recs.size() ? &recs[k - 1] : nullptr; };
    m.on_retire = [&](uint64_t k, uint64_t c) { if (k <= recs.size()) retire[k] = c; };
    m.on_write = [&](uint64_t k, uint64_t c, uint32_t) { wcyc[k].push_back(c); };
    // the last record has no successor: stop when it retires or when the model needs more
    while (retire[nrec] == 0 && m.cycle() < 64 * recs.size() + 1000) {
        if (!m.step()) break;
        if (!m.error.empty()) { std::fprintf(stderr, "%s\n", m.error.c_str()); return 1; }
    }
    if (m.bus_di_from_ma) std::fprintf(stderr, "note: an instruction word was latched while MA held the bus\n");
    for (size_t i = 0; i < nrec; i++) {
        if (!retire[i + 1]) { std::fprintf(stderr, "model stopped before instruction %zu retired\n", i + 1); return 1; }
        auto &wc = wcyc[i + 1];
        for (size_t j = 0; j < wlines[i].size(); j++) {
            std::istringstream ss(wlines[i][j]);
            std::string k, c, rest;
            ss >> k >> c;
            std::getline(ss, rest);
            std::printf("W %llu%s\n", (unsigned long long)(j < wc.size() ? wc[j] : 0), rest.c_str());
        }
        std::string l = ilines[i];
        l = l.substr(0, l.rfind(' '));
        std::printf("%s %llu\n", l.c_str(), (unsigned long long)retire[i + 1]);
    }
    return 0;
}
