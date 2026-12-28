// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK, DS Video Capture and Main Memory Display Mode. Arm a capture
// during one frame, record the top-left rectangle of the next frame.
module nds_video_capture (
    input  logic clk, reset, ce,
    input  logic [11:0] line_cycle,
    input  logic [8:0] line,
    input  logic [7:0] dot,
    input  logic draw,
    input  logic write_config, write_fifo,
    input  logic [31:0] wdata,
    input  logic [3:0] wstrb,
    output logic [31:0] control,
    input  logic [3:0] mode_block,
    input  logic [14:0] composed,
    input  logic [15:0] lcdc, geometry,
    output logic [14:0] direct_rgb,
    output logic [18:2] lcdc_addr,
    output logic capture,
    output logic [18:1] dest,
    output logic [15:0] sample
);
    logic active;
    localparam logic [31:0] MASK = 32'hef3f_1f1f;
    wire [31:0] mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    wire [1:0] size = control[21:20];
    wire [1:0] source = control[30:29];
    wire [1:0] mode = mode_block[1:0];
    wire [7:0] height = size == 1 ? 64 : size == 3 ? 192 : 128;
    wire [14:0] offset = mode == 2 ? 15'd0 : {control[27:26],13'd0};
    wire [15:0] linear = size == 0 ? {1'b0,line[7:0],dot[6:0]} : {line[7:0],dot};
    assign lcdc_addr = {mode_block[3:2], offset + {line[7:0],dot[7:1]}};
    assign dest = {control[17:16], {control[19:18],14'd0} + linear};
    assign capture = active && draw && (size != 0 || !dot[7]) && line[7:0] < height;

    always_ff @(posedge clk) begin
        if (reset) begin
            active <= 0;
            control <= 0;
        end else if (ce) begin
            if (write_config) begin
                control <= (control & ~mask) | (wdata & mask & MASK);
                if (wstrb[3] && !wdata[31]) active <= 0;
            end
            // A simultaneous high-byte store is effective at line zero.
            if (line == 262 && line_cycle == 2129)
                active <= write_config && wstrb[3] ? wdata[31] : control[31];
            if (line == 191 && line_cycle == 2129 && active) begin
                control[31] <= 0;
                active <= 0;
            end
        end
    end

    // Dot pairs share one FIFO word. Display and capture share the same tap.
    (* ramstyle = "MLAB" *) logic [3:0][31:0] fifo;
    logic [1:0] head, tail;
    logic [2:0] count;
    wire pop = draw && dot[0] && count != 0 && (mode == 3 ||
        (active && source != 0 && control[25]));
    wire write_word = write_fifo && &wstrb;
    wire push = write_word && (count < 4 || pop);
    // An empty FIFO can receive the pair on the even dot's draw edge.
    // Forward only that low half. The odd dot reads the queued word.
    wire [31:0] word_data = count != 0 ? fifo[head] :
                            write_word ? {16'd0,wdata[15:0]} : 32'd0;
    wire [15:0] from_fifo = dot[0] ? word_data[31:16] : word_data[15:0];
    always_ff @(posedge clk) begin
        if (reset || (ce && line == 191 && line_cycle == 2129)) begin
            head <= 0;
            tail <= 0;
            count <= 0;
        end else if (ce) begin
            if (pop) head <= head + 1'b1;
            if (push) begin
                fifo[tail] <= wdata;
                tail <= tail + 1'b1;
            end
            if (push && !pop) count <= count + 1'b1;
            if (pop && !push) count <= count - 1'b1;
        end
    end

    wire [15:0] a = control[24] ? geometry : {1'b1,composed};
    wire [15:0] b = control[25] ? from_fifo : lcdc;
    wire [4:0] wa = !a[15] ? 0 : control[4:0] > 16 ? 16 : control[4:0];
    wire [4:0] wb = !b[15] ? 0 : control[12:8] > 16 ? 16 : control[12:8];
    wire [15:0] mixed;
    assign mixed[15] = |wa || |wb;
    for (genvar n = 0; n < 15; n += 5) begin : g_channel
        wire [9:0] weighted = a[n+:5]*wa + b[n+:5]*wb;
        assign mixed[n+:5] = weighted[9] ? 31 : weighted[8:4];
        wire unused = &{1'b0,weighted[3:0]};
    end
    assign direct_rgb = mode == 3 ? from_fifo[14:0] : lcdc[14:0];
    assign sample = source == 0 ? a : source == 1 ? b : mixed;
endmodule
