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

// Each signed product fits int64_t. Sum modulo 2^64 to define overflow
// even for four copies of INT32_MIN squared. Shift only after summing.
static Matrix multiply(const Matrix& lhs, const Matrix& rhs) {
    auto signed_word=[](uint32_t x) { return int64_t(x ^ 0x80000000u) - 0x80000000LL; };
    Matrix result;
    for (unsigned i=0; i<16; ++i) {
        uint64_t sum=0;
        for (unsigned k=0; k<4; ++k)
            sum+=uint64_t(signed_word(lhs[i/4*4+k]) * signed_word(rhs[k*4+i%4]));
        result[i]=uint32_t(sum>>12);
    }
    return result;
}

struct Test {
    Vnds_video_matrix m;
    void tick(bool enable = true) {
        check(!enable || !m.ce, "missing master clock between bus enables");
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
    void finish(unsigned cycles=0) {
        unsigned n=0;
        for (; m.busy; ++n) {
            check(n<64, "matrix command timeout");
            tick(false);
            if (n%5==2) tick(false);
            tick();
        }
        check(!cycles || n==cycles, "matrix command latency");
    }
    void matrix(unsigned op, const Matrix& data, unsigned cycles) {
        for (unsigned i=0; i<16; ++i) send(op,data[i],i,i==15);
        finish(cycles);
    }
    void load(unsigned mode, const Matrix& data) {
        send(0x10,mode);
        matrix(0x16,data,17);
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

static void arithmetic(Test& t, const Matrix& identity) {
    for (unsigned n=0; n<16; ++n) {
        Matrix a=pattern(17+2*n), b=pattern(18+2*n);
        if (!n) {
            for (unsigned k=0; k<4; ++k) {
                a[k]=1;
                a[12+k]=b[4*k]=0x80000000u;
                b[4*k+1]=4095;
                b[4*k+2]=0xffffffffu;
            }
            a[7]=b[7]=0x7fffffffu;
        }
        t.reset();
        t.load(0,b);
        t.matrix(0x18,a,32);
        const Matrix projection=multiply(a,b);
        if (!n) check(projection[1]==3 && projection[2]==0xffffffffu && !projection[12],
                      "fractional carry or signed wrap in reference");
        t.expect(projection,identity);

        t.load(2,a);
        t.matrix(0x18,b,48); // Update both position and direction.
        const Matrix direction=multiply(b,a);
        t.expect(multiply(direction,projection),direction);
        const Matrix c=pattern(97+n);
        t.load(1,b);
        t.matrix(0x18,c,32); // Position only.
        const Matrix clip=multiply(multiply(c,b),projection);
        t.expect(clip,direction);
        t.load(3,c);
        t.matrix(0x18,a,32);
        t.expect(clip,direction);

        // The texture command uses signed 12.4 inputs and two unit terms.
        t.m.tex_mode=1;
        t.send(0x22,0x7fff8000);
        t.finish(2);
        const auto tex=multiply({0xffff8000u,32767,1,1},multiply(a,c));
        check(t.m.texcoord==((tex[1]<<16)|(tex[0]&65535)), "signed texture coordinate");

        t.send(0x71,0x7fff8000,0,false);
        t.send(0x71,0xffff,1);
        t.finish(4);
        const auto point=multiply({0xffff8000u,32767,0xffffffffu,4096},clip);
        for (unsigned i=0; i<4; ++i)
            check(t.read(0x620+4*i)==point[i], "signed position test");
        t.send(0x72,0x200u|(0x1ffu<<10)|(0x3ffu<<20));
        t.finish(4);
        const auto vector=multiply({0xfffff000u,4088,0xfffffff8u,0},direction);
        for (unsigned i=0; i<4; ++i)
            check(t.m.transformed[i]==vector[i], "signed direction test");
    }
}

// Dirty every spare slot with full matrices before short loads and saves.
// The implicit entries of a partial operand must still come from identity.
static void short_forms(Test& t, const Matrix& identity) {
    const Matrix x=pattern(72), y=pattern(73);
    auto short_matrix=[&](unsigned op, const Matrix& m, unsigned words, unsigned cycles) {
        for (unsigned i=0; i<words; ++i) t.send(op,m[i+i/3],i,i+1==words);
        t.finish(cycles);
    };
    Matrix a=pattern(91), b=pattern(92);
    for (unsigned i=0; i<16; ++i) {
        if (i%4==3) a[i]=identity[i];
        if (i%4==3 || i>=12) b[i]=identity[i];
    }
    t.reset();
    t.load(2,x);
    t.load(2,y);
    short_matrix(0x17,a,12,17);
    t.expect(a,a);
    t.transfer(0x13,20,a,a);
    short_matrix(0x1a,b,9,48);
    const Matrix product=multiply(b,a);
    t.expect(product,product);
    t.transfer(0x14,20,product,product);
    t.expect(a,a);

    // Scale feeds CLIP immediately. Translation goes through DIRECTION
    // first. Expose row 3 in the direction registers by swapping rows.
    Matrix scale=identity, move=identity, swap=identity;
    for (unsigned i=0; i<3; ++i) {
        scale[5*i]=x[i];
        move[12+i]=y[i];
        t.send(0x1b,scale[5*i],i,i==2);
    }
    t.finish(32);
    t.expect(multiply(scale,a),a);
    for (unsigned i=0; i<3; ++i) t.send(0x1c,move[12+i],i,i==2);
    t.finish(48);
    swap[0]=swap[15]=0;
    swap[3]=swap[12]=4096;
    t.matrix(0x18,swap,48);
    t.expect(multiply(swap,multiply(move,multiply(scale,a))),multiply(swap,multiply(move,a)));
    t.load(2,a);

    // Updating projection and texture several times must preserve their
    // independent saved slots, including the omitted fourth column.
    for (unsigned mode : {0u,3u}) {
        t.load(mode,x);
        t.load(mode,y);
        short_matrix(0x17,a,12,17);
        t.send(0x13);
        t.load(mode,y);
        t.matrix(0x18,x,32);
        short_matrix(0x19,a,12,32);
        t.send(0x14);
        t.finish(17);
    }
    t.expect(multiply(a,a),a);
    t.m.tex_mode=1;
    t.send(0x22,0x76548000);
    t.finish(2);
    const auto tex=multiply({0xffff8000u,0x7654,1,1},a);
    check(t.m.texcoord==((tex[1]<<16)|(tex[0]&65535)), "short texture restore");
}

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
    t.tick(false);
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
    for (int i=0; i<9; ++i) { t.tick(false); t.tick(); }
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
    short_forms(t,identity);
    arithmetic(t,identity);
    std::cout << "PASS matrix stacks, atomic restore, signed products, fractional carries, "
                 "all modes, command latency, CE stalls and reset\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}
