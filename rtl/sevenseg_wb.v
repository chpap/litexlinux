// 7-segment display peripheral with a 32-bit Wishbone classic slave.
//
// wb_adr_i is a WORD address, as LiteX uses by default: byte offset 0x04 is
// wb_adr_i = 1. The slave decodes 10 bits, one 4 KiB region.
//
//   Byte offset  Register   Access  Contents
//   0x00         ID         RO      0x53534701 ("SSG", version 1)
//   0x04         CTRL       RW      [0] enable, [15:8] brightness
//   0x08         DIGITS_LO  RW      digits 3..0, 8 bits each, digit 0 in [7:0]
//   0x0C         DIGITS_HI  RW      digits 7..4, 8 bits each, digit 4 in [7:0]
//
// Digit bytes are raw segments {dp,g,f,e,d,c,b,a}, 1 is lit, whatever the pin
// polarity. Other bits and offsets read as zero and ignore writes, but are
// still acknowledged so that a stray access cannot hang the bus.
// Reset state: disabled, brightness 255, all digits blank.

`default_nettype none

module sevenseg_wb #(
    parameter integer CLK_HZ         = 75_000_000, // Must match the frequency of clk.
    parameter integer DIGIT_HZ       = 1000,
    parameter integer NUM_DIGITS     = 8,
    parameter integer BLANK_STEPS    = 8,
    parameter [0:0]   SEG_ACTIVE_LOW = 1'b1,
    parameter [0:0]   AN_ACTIVE_LOW  = 1'b1
) (
    input  wire                  clk,
    input  wire                  rst, // Synchronous, active high.

    input  wire [9:0]            wb_adr_i,
    input  wire [31:0]           wb_dat_i,
    output reg  [31:0]           wb_dat_o,
    input  wire [3:0]            wb_sel_i,
    input  wire                  wb_we_i,
    input  wire                  wb_cyc_i,
    input  wire                  wb_stb_i,
    output reg                   wb_ack_o,

    output wire [7:0]            seg, // {dp,g,f,e,d,c,b,a}
    output wire [NUM_DIGITS-1:0] an
);
    localparam [31:0] ID_VALUE = 32'h5353_4701;

    localparam [9:0] ADR_ID        = 10'd0;
    localparam [9:0] ADR_CTRL      = 10'd1;
    localparam [9:0] ADR_DIGITS_LO = 10'd2;
    localparam [9:0] ADR_DIGITS_HI = 10'd3;

    reg        enable;
    reg [7:0]  brightness;
    reg [63:0] digits;

    // One acknowledge per transfer, one cycle after the request.
    wire request = wb_cyc_i && wb_stb_i && !wb_ack_o;
    wire write   = request && wb_we_i;

    integer i;

    initial begin
        enable     = 1'b0;
        brightness = 8'hff;
        digits     = 64'd0;
        wb_ack_o   = 1'b0;
        wb_dat_o   = 32'd0;
    end

    always @(posedge clk) begin
        wb_ack_o <= request;

        if (request) begin
            case (wb_adr_i)
                ADR_ID:        wb_dat_o <= ID_VALUE;
                ADR_CTRL:      wb_dat_o <= {16'd0, brightness, 7'd0, enable};
                ADR_DIGITS_LO: wb_dat_o <= digits[31:0];
                ADR_DIGITS_HI: wb_dat_o <= digits[63:32];
                default:       wb_dat_o <= 32'd0;
            endcase
        end

        if (write && wb_adr_i == ADR_CTRL) begin
            if (wb_sel_i[0]) enable     <= wb_dat_i[0];
            if (wb_sel_i[1]) brightness <= wb_dat_i[15:8];
        end

        for (i = 0; i < 4; i = i + 1) begin
            if (write && wb_sel_i[i]) begin
                if (wb_adr_i == ADR_DIGITS_LO) digits[8*i      +: 8] <= wb_dat_i[8*i +: 8];
                if (wb_adr_i == ADR_DIGITS_HI) digits[8*i + 32 +: 8] <= wb_dat_i[8*i +: 8];
            end
        end

        if (rst) begin
            enable     <= 1'b0;
            brightness <= 8'hff;
            digits     <= 64'd0;
            wb_ack_o   <= 1'b0;
            wb_dat_o   <= 32'd0;
        end
    end

    sevenseg_scan #(
        .CLK_HZ         (CLK_HZ),
        .DIGIT_HZ       (DIGIT_HZ),
        .NUM_DIGITS     (NUM_DIGITS),
        .BLANK_STEPS    (BLANK_STEPS),
        .SEG_ACTIVE_LOW (SEG_ACTIVE_LOW),
        .AN_ACTIVE_LOW  (AN_ACTIVE_LOW)
    ) scan (
        .clk        (clk),
        .rst        (rst),
        .enable     (enable),
        .brightness (brightness),
        .patterns   (digits),
        .seg        (seg),
        .an         (an)
    );
endmodule

`default_nettype wire
