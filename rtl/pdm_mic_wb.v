// PDM microphone peripheral with a 32-bit Wishbone classic slave.
//
// Drives the microphone's clock, turns its 1-bit stream into 16-bit samples and
// keeps up to 1024 of them in a FIFO.
//
// wb_adr_i is a WORD address, as LiteX uses by default: byte offset 0x04 is
// wb_adr_i = 1. The slave decodes 10 bits, one 4 KiB region.
//
//   Byte offset  Register  Access  Contents
//   0x00         ID        RO      0x50444D01 ("PDM", version 1)
//   0x04         CTRL      RW      [0] enable
//   0x08         RATE      RO      samples per second
//   0x0C         STATUS    RO      [10:0] samples in the FIFO, [31] samples were lost
//   0x10         DATA      RO      [15:0] signed sample, [31] valid. Reading removes it.
//
// Other bits and offsets read as zero and ignore writes, but are still
// acknowledged so that a stray access cannot hang the bus.
// When disabled, the clock stops, which puts the microphone to sleep, and the
// FIFO and STATUS are cleared. When the FIFO is full, new samples are lost.

`default_nettype none

module pdm_mic_wb #(
    parameter integer CLK_HZ   = 75_000_000, // Must match the frequency of clk.
    parameter integer CLK_DIV  = 32          // clk cycles per microphone clock, even, 8 or more.
) (
    input  wire        clk,
    input  wire        rst, // Synchronous, active high.

    input  wire [9:0]  wb_adr_i,
    input  wire [31:0] wb_dat_i,
    output reg  [31:0] wb_dat_o,
    input  wire [3:0]  wb_sel_i,
    input  wire        wb_we_i,
    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    output reg         wb_ack_o,

    output wire        mic_clk,
    input  wire        mic_data,
    output wire        mic_lr_sel
);
    localparam integer DECIMATION = 128; // Fixed: the filter's gain depends on it.

    localparam [31:0] ID_VALUE = 32'h5044_4D01;
    localparam [31:0] RATE     = CLK_HZ / (CLK_DIV * DECIMATION);

    localparam [9:0] ADR_ID     = 10'd0;
    localparam [9:0] ADR_CTRL   = 10'd1;
    localparam [9:0] ADR_RATE   = 10'd2;
    localparam [9:0] ADR_STATUS = 10'd3;
    localparam [9:0] ADR_DATA   = 10'd4;

    reg         enable;
    reg         lost;
    reg  [15:0] fifo [0:1023];
    reg  [10:0] wptr, rptr; // The top bit tells full from empty.
    reg  [15:0] head;       // fifo[rptr], one cycle late...
    reg         have;       // ...and so is this: head holds a sample.
    wire [10:0] level = wptr - rptr;
    wire        full  = level[10];

    wire               sample_valid;
    wire signed [15:0] sample;

    // One acknowledge per transfer, one cycle after the request.
    wire request = wb_cyc_i && wb_stb_i && !wb_ack_o;
    wire pop     = request && !wb_we_i && wb_adr_i == ADR_DATA && have;

    initial begin
        enable   = 1'b0;
        lost     = 1'b0;
        have     = 1'b0;
        wptr     = 11'd0;
        rptr     = 11'd0;
        wb_ack_o = 1'b0;
        wb_dat_o = 32'd0;
    end

    always @(posedge clk) begin
        if (sample_valid && !full) fifo[wptr[9:0]] <= sample;
        head <= fifo[rptr[9:0]];
    end

    always @(posedge clk) begin
        wb_ack_o <= request;
        have     <= level != 11'd0;

        if (request) begin
            case (wb_adr_i)
                ADR_ID:     wb_dat_o <= ID_VALUE;
                ADR_CTRL:   wb_dat_o <= {31'd0, enable};
                ADR_RATE:   wb_dat_o <= RATE;
                ADR_STATUS: wb_dat_o <= {lost, 20'd0, level};
                ADR_DATA:   wb_dat_o <= have ? {1'b1, 15'd0, head} : 32'd0;
                default:    wb_dat_o <= 32'd0;
            endcase
            if (wb_we_i && wb_sel_i[0] && wb_adr_i == ADR_CTRL) enable <= wb_dat_i[0];
        end

        if (pop) rptr <= rptr + 11'd1;
        if (sample_valid) begin
            if (full) lost <= 1'b1;
            else      wptr <= wptr + 11'd1;
        end

        if (!enable) begin
            lost <= 1'b0;
            have <= 1'b0;
            wptr <= 11'd0;
            rptr <= 11'd0;
        end

        if (rst) begin
            enable   <= 1'b0;
            lost     <= 1'b0;
            have     <= 1'b0;
            wptr     <= 11'd0;
            rptr     <= 11'd0;
            wb_ack_o <= 1'b0;
            wb_dat_o <= 32'd0;
        end
    end

    pdm_filter #(.CLK_DIV(CLK_DIV)) filter (
        .clk          (clk),
        .rst          (rst || !enable),
        .pdm_clk      (mic_clk),
        .pdm_data     (mic_data),
        .sample_valid (sample_valid),
        .sample       (sample)
    );

    // Low: the microphone drives its data while the clock is low.
    assign mic_lr_sel = 1'b0;

    wire _unused = &{1'b0, wb_dat_i[31:1], wb_sel_i[3:1]};
endmodule

`default_nettype wire
