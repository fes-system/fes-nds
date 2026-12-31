// SPDX-License-Identifier: GPL-3.0-or-later
// Native side-by-side panels. Interleave writes to the two halves of the
// shared capture line buffer, so the bottom screen needs no frame store.
module nds_display (
    input logic clk, reset, pixel_valid,
    input logic [7:0] pixel_x, pixel_y,
    input logic [14:0] top_rgb, bottom_rgb,
    input logic [63:0] clocks,
    input logic beacon_valid,
    input logic [31:0] beacon_word,
    output logic [27:0] avm_address,
    output logic [7:0] avm_burstcount,
    output logic avm_write,
    output logic [127:0] avm_writedata,
    output logic [15:0] avm_byteenable,
    input logic avm_waitrequest
);
    function automatic logic [15:0] rgb565(input logic [14:0] pixel);
        rgb565 = {pixel[4:0],pixel[9:5],pixel[9],pixel[14:10]};
    endfunction
    logic [127:0] top, bottom;
    logic [1:0] pending;
    logic [7:0] y;
    logic [4:0] pair_index;
    logic frame_done;
    wire last_pair = pair_index == 31 && y == 191;

    // Eight paired pixels generate two successive writes. The DS emits
    // pixels at least twelve master clocks apart. Don't gate the second
    // write or the end-of-frame strobe with the guest clock enable.
    always_ff @(posedge clk) begin
        if (reset) begin
            pending <= 0;
            frame_done <= 0;
        end else begin
            pending <= {pending[0], pixel_valid && pixel_x[2:0] == 7};
            frame_done <= pending[1] && last_pair;
            if (pixel_valid) begin
                top[{pixel_x[2:0],4'd0}+:16] <= rgb565(top_rgb);
                bottom[{pixel_x[2:0],4'd0}+:16] <= rgb565(bottom_rgb);
                pair_index <= pixel_x[7:3];
                y <= pixel_y;
            end
        end
    end

    wire metadata;
    wire [5:0] palette;
    fes_de25_raw_capture_dyn #(
        .CAPTURE_BASE(28'h000a0000), .SLOT_WORDS(28'h00020000),
        .STRIDE_WORDS(16'd100), .PALETTE_WORDS(7'd0),
        .LINE_BEAT_BITS(7), .META_BITS(1), .FORMAT_MAGIC(32'h36355646)
    ) capture (
        .clk, .reset,
        .line_we(|pending), .line_y({2'd0,y}), .line_beat({1'b0,pending[1],pair_index}),
        .line_data(pending[1] ? bottom : top), .frame_done,
        .frame_width(10'd512), .frame_height(10'd192), .frame_beats(7'd64),
        .frame_meta(1'b0), .frame_interlaced(1'b0), .frame_field(1'b0),
        .active_meta(metadata), .pal_beat(palette), .pal_data(128'd0),
        .beacon_valid, .beacon_word, .clocks,
        .avm_address, .avm_burstcount, .avm_write, .avm_writedata, .avm_byteenable, .avm_waitrequest
    );
    wire unused = &{1'b0,metadata,palette};
endmodule
