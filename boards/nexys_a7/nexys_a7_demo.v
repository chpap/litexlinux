// Standalone Nexys A7 check for the display core, with no SoC.
//
// After reset it writes the registers over Wishbone, and the display should
// read "76543210" from left to right, with the decimal point lit on the
// rightmost digit only.

`default_nettype none

module nexys_a7_demo #(
    parameter integer CLK_HZ   = 100_000_000,
    parameter integer DIGIT_HZ = 1000
) (
    input  wire       clk100mhz,
    input  wire       cpu_resetn,
    output wire [7:0] seg,
    output wire [7:0] an
);
    (* ASYNC_REG = "TRUE" *) reg [1:0] rst_sync = 2'b11;
    always @(posedge clk100mhz) rst_sync <= {rst_sync[0], ~cpu_resetn};
    wire rst = rst_sync[1];

    reg  [1:0]  index = 2'd0;
    wire        busy  = (index != 2'd3);
    wire        ack;
    reg  [9:0]  adr;
    reg  [31:0] dat;

    always @(*) begin
        case (index)
            2'd0:    begin adr = 10'd2; dat = 32'h4f5b_06bf; end // Digits 3 2 1 0.
            2'd1:    begin adr = 10'd3; dat = 32'h077d_6d66; end // Digits 7 6 5 4.
            default: begin adr = 10'd1; dat = 32'h0000_ff01; end // Full brightness, enable.
        endcase
    end

    always @(posedge clk100mhz) begin
        if (rst)              index <= 2'd0;
        else if (busy && ack) index <= index + 2'd1;
    end

    /* verilator lint_off PINCONNECTEMPTY */
    sevenseg_wb #(
        .CLK_HZ   (CLK_HZ),
        .DIGIT_HZ (DIGIT_HZ)
    ) display (
        .clk      (clk100mhz),
        .rst      (rst),
        .wb_adr_i (adr),
        .wb_dat_i (dat),
        .wb_dat_o (),
        .wb_sel_i (4'hf),
        .wb_we_i  (1'b1),
        .wb_cyc_i (busy),
        .wb_stb_i (busy),
        .wb_ack_o (ack),
        .seg      (seg),
        .an       (an)
    );
    /* verilator lint_on PINCONNECTEMPTY */
endmodule

`default_nettype wire
