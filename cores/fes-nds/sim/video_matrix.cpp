// SPDX-License-Identifier: GPL-3.0-or-later
// Drive accepted GX commands and read matrices through their MMIO ports.
#include "Vnds_video_matrix.h"
#include <array>
#include <cstdint>
#include <iostream>
#include <stdexcept>

using Matrix = std::array<uint32_t,16>;
static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}
static Matrix pattern(uint32_t seed) {
    Matrix m;
    for (auto& x : m) x = seed = seed * 1664525u + 1013904223u;
    return m;
}

struct Test {
    Vnds_video_matrix m;
    void tick(bool enable = true) {
        m.ce = enable;
        m.clk = 0;
        m.eval();
        m.clk = 1;
        m.eval();
    }
    void reset() {
        m.accept = m.box_start = m.clear_error = m.tex_mode = 0;
        m.reset = 1;
        tick(false);
        m.reset = 0;
        check(!m.busy && !m.stack_busy && !m.stack_level &&
              !m.error_flag && !m.proj_level, "reset while paused");
    }
    void send(unsigned op, uint32_t data = 0, unsigned arg = 0, bool last = true) {
        check(!m.busy, "command while busy");
        m.opcode = op;
        m.param = data;
        m.arg = arg;
        m.last = last;
        m.accept = 1;
        tick(false);
        check(!m.busy, "paused command accepted");
        tick();
        // The FIFO advances immediately on acceptance.
        m.accept = 0;
        m.opcode = 0x15;
        m.arg = 0;
        m.param = ~data;
    }
    void finish() {
        for (unsigned n=0; m.busy; ++n) {
            check(n<64, "matrix command timeout");
            tick(false);
            tick();
        }
    }
    void load(unsigned mode, const Matrix& matrix) {
        send(0x10,mode);
        for (unsigned i=0; i<16; ++i) send(0x16,matrix[i],i,i==15);
        finish();
    }
    uint32_t read(unsigned offset) {
        m.addr = offset/4;
        m.eval();
        return m.rdata;
    }
    // The position matrix is visible through CLIPMTX with identity projection.
    void expect(const Matrix& clip, const Matrix& direction) {
        for (unsigned i=0; i<16; ++i)
            check(read(0x640+4*i)==clip[i], "clip readback");
        for (unsigned i=0; i<9; ++i)
            check(read(0x680+4*i)==direction[i+i/3], "direction readback");
    }
    void transfer(unsigned op, unsigned slot, const Matrix& pos, const Matrix& dir) {
        send(op,slot);
        unsigned n = 0;
        while (m.busy) {
            check(n<32 && m.stack_busy, "modelview busy");
            for (unsigned i=0; i<=n%4; ++i) {
                tick(false);
                check(m.stack_busy && m.busy, "paused transfer advanced");
            }
            expect(pos,dir); // Both visible matrices stay old until commit.
            tick();
            ++n;
        }
        check(n==((op&1) ? 16u : 32u) && !m.stack_busy, "stack transfer length");
    }
};

int main() try {
    Test t;
    Matrix identity{};
    for (unsigned i=0; i<16; i+=5) identity[i]=4096;
    const Matrix a=pattern(1), b=pattern(2), c=pattern(3), d=pattern(4);
    t.reset();
    t.load(2,b);
    t.load(1,a);
    t.transfer(0x11,0,a,b); // Push slot 0 from mode 1.
    check(t.m.stack_level==1, "push level");
    t.load(2,d);
    t.load(1,c);
    t.send(0x10,2);
    t.transfer(0x13,30,c,d);
    check(t.m.stack_level==1 && !t.m.error_flag, "store changed level");
    t.transfer(0x12,1,c,d); // Pop from mode 2 uses the decremented pointer.
    check(!t.m.stack_level, "pop level");
    t.expect(a,b);
    t.send(0x10,1);
    t.transfer(0x14,30,a,b);
    t.expect(c,d);
    t.transfer(0x13,31,c,d);
    check(t.m.error_flag, "reserved slot error");
    t.m.clear_error = 1;
    t.tick();
    t.m.clear_error = 0;
    t.transfer(0x14,0,c,d);
    t.expect(a,b);
    check(!t.m.error_flag, "clear error");
    // Multiply by a row permutation so direction's fourth row, which
    // has no direct readback, reaches the visible portion of the matrix.
    t.send(0x10,2);
    t.transfer(0x11,0,a,b);
    Matrix p{}, q{};
    for (unsigned i=0; i<16; ++i) {
        t.send(0x18,i%4==(i/4+3)%4 ? 4096 : 0,i,i==15);
        p[i]=a[(i+12)%16];
        q[i]=b[(i+12)%16];
    }
    t.finish();
    t.expect(p,q);
    t.send(0x10,1);
    t.transfer(0x12,1,p,q);
    t.expect(a,b);
    t.send(0x14,30);
    for (int i=0; i<9; ++i) t.tick();
    t.reset();
    t.expect(identity,identity);

    // Projection and texture each have an independent one-entry stack.
    Matrix scale=identity;
    scale[0]=8192;
    scale[5]=12288;
    for (unsigned op : {0x11u,0x13u}) {
        t.load(0,a);
        t.send(op);
        check(bool(t.m.proj_level)==(op==0x11), "projection level");
        t.load(3,scale);
        t.send(op);
        t.load(0,identity);
        t.send(op+1,1);
        t.finish();
        t.expect(a,identity);
        check(!t.m.proj_level, "projection pop");
        t.load(3,identity);
        t.send(op+1,1);
        t.finish();
        t.m.tex_mode = 1;
        t.send(0x22,(9u<<16)|7);
        t.finish();
        check(t.m.texcoord==((27u<<16)|14), "texture restore");
        t.expect(a,identity);
    }
    std::cout << "PASS matrix stacks, unequal position/direction, atomic restore, CE stalls and reset\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}
