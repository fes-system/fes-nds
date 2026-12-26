// SPDX-License-Identifier: GPL-3.0-or-later
// Independent ARM9 integer divide and square root. Operand writes restart
// the selected unit, including a write while an older operation is busy.
module nds_aux_math (
    input  logic clk, reset, ce, valid,
    input  logic [31:0] addr, wdata,
    input  logic [3:0] wstrb,
    output logic hit,
    output logic [31:0] rdata
);
    localparam logic [31:0] DIVCNT = 32'h0400_0280, NUM = 32'h0400_0290,
        DEN = 32'h0400_0298, QUO = 32'h0400_02a0, REM = 32'h0400_02a8,
        SQRTCNT = 32'h0400_02b0, ROOT = 32'h0400_02b4, PARAM = 32'h0400_02b8;
    logic [1:0] mode;
    logic wide_root, div_zero;
    logic [63:0] numerator, denominator, quotient, remainder, argument;
    logic [31:0] root;
    logic [5:0] div_cycles;
    logic [3:0] root_cycles;
    wire reading = wstrb == 0;
    wire [31:0] mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    wire [31:0] merged = (rdata & ~mask) | (wdata & mask);
    wire [1:0] new_mode = addr == DIVCNT ? merged[1:0] : mode;
    logic div_start, root_start;

    always_comb begin
        hit = valid;
        rdata = 0;
        div_start = 0;
        root_start = 0;
        case (addr)
            DIVCNT: begin
                rdata = {16'd0, |div_cycles, div_zero, 12'd0, mode};
                div_start = valid && |wstrb[1:0];
                hit = valid && (reading || |wstrb[1:0]);
            end
            NUM, NUM+4, DEN, DEN+4: begin
                rdata = addr[3] ? denominator[addr[2]*32 +: 32] : numerator[addr[2]*32 +: 32];
                div_start = valid && !reading;
            end
            QUO, QUO+4, REM, REM+4: begin
                hit = valid && reading;
                rdata = addr[3] ? remainder[addr[2]*32 +: 32] : quotient[addr[2]*32 +: 32];
            end
            SQRTCNT: begin
                rdata = {16'd0, |root_cycles, 14'd0, wide_root};
                root_start = valid && |wstrb[1:0];
                hit = valid && (reading || |wstrb[1:0]);
            end
            ROOT: begin
                hit = valid && reading;
                rdata = root;
            end
            PARAM, PARAM+4: begin
                rdata = argument[addr[2]*32 +: 32];
                root_start = valid && !reading;
            end
            default: hit = 0;
        endcase
    end

    // Two restoring divide steps per system cycle, plus initialization
    // and publishing the signed result (18 cycles for 32/32, 34 otherwise).
    wire [63:0] n = mode == 0 ? {{32{numerator[31]}}, numerator[31:0]} : numerator;
    wire [63:0] d = mode == 2 ? denominator : {{32{denominator[31]}}, denominator[31:0]};
    wire [63:0] magnitude = n[63] ? -n : n;
    logic [63:0] divisor;
    logic [127:0] work, next_work;
    always_comb begin
        next_work = work;
        for (int i = 0; i < 2; i++) begin
            next_work = next_work << 1;
            if (next_work[127:64] >= divisor) begin
                next_work[127:64] = next_work[127:64] - divisor;
                next_work[0] = 1;
            end
        end
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            mode <= 0;
            numerator <= 0;
            denominator <= 0;
            quotient <= 0;
            remainder <= 0;
            div_cycles <= 0;
            div_zero <= 0;
        end else if (ce) begin
            if (div_start) begin
                mode <= new_mode;
                if (addr == NUM || addr == NUM+4) numerator[addr[2]*32 +: 32] <= merged;
                if (addr == DEN || addr == DEN+4) denominator[addr[2]*32 +: 32] <= merged;
                div_cycles <= new_mode == 0 ? 6'd18 : 6'd34;
            end else if (div_cycles != 0) begin
                div_cycles <= div_cycles - 1'b1;
                if (div_cycles == (mode == 0 ? 18 : 34)) begin
                    divisor <= d[63] ? -d : d;
                    work <= {64'd0, mode == 0 ? magnitude << 32 : magnitude};
                    // DIV0 tests both halves even with a 32-bit divisor.
                    div_zero <= denominator == 0;
                end else if (div_cycles != 1) begin
                    work <= next_work;
                end else if (d == 0) begin
                    // In 32/32 mode overflow inverts the upper quotient word.
                    quotient <= (n[63] ? 64'd1 : -64'd1) ^
                                (mode == 0 ? 64'hffff_ffff_0000_0000 : 64'd0);
                    remainder <= n;
                end else begin
                    quotient <= (n[63] ^ d[63]) ? -work[63:0] : work[63:0];
                    remainder <= n[63] ? -work[127:64] : work[127:64];
                end
            end
        end
    end

    // Three base-four digits per cycle. A leading zero pair makes 33
    // digits, so setup + 11 iterations + publish is exactly 13 cycles.
    logic [65:0] stream, next_stream;
    logic [33:0] residue, next_residue, trial;
    logic [31:0] partial, next_partial;
    always_comb begin
        next_stream = stream;
        next_residue = residue;
        next_partial = partial;
        for (int i = 0; i < 3; i++) begin
            next_residue = (next_residue << 2) | {32'd0, next_stream[65:64]};
            next_stream = next_stream << 2;
            trial = {next_partial, 2'b01};
            next_partial = next_partial << 1;
            if (next_residue >= trial) begin
                next_residue = next_residue - trial;
                next_partial[0] = 1;
            end
        end
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            argument <= 0;
            root <= 0;
            wide_root <= 0;
            root_cycles <= 0;
        end else if (ce) begin
            if (root_start) begin
                if (addr == SQRTCNT) wide_root <= merged[0];
                else argument[addr[2]*32 +: 32] <= merged;
                root_cycles <= 13;
            end else if (root_cycles != 0) begin
                root_cycles <= root_cycles - 1'b1;
                if (root_cycles == 13) begin
                    stream <= {2'd0, wide_root ? argument : {32'd0, argument[31:0]}};
                    residue <= 0;
                    partial <= 0;
                end else if (root_cycles != 1) begin
                    stream <= next_stream;
                    residue <= next_residue;
                    partial <= next_partial;
                end else root <= partial;
            end
        end
    end
endmodule
