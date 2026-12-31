// PWM audio output with a 32-bit Wishbone classic slave.
//
// Plays signed 16-bit mono samples from a FIFO of 2048 on the board's audio jack.
//
// wb_adr_i is a WORD address, as LiteX uses by default: byte offset 0x04 is
// wb_adr_i = 1. The slave decodes 10 bits, one 4 KiB region.
//
//   Byte offset  Register  Access  Contents
//   0x00         ID        RO      0x50574D01 ("PWM", version 1)
//   0x04         CTRL      RW      [0] run, [1] amplifier on, [2] interrupt enable,
//                                  [8] write 1 to empty the FIFO, reads as 0
//   0x08         CLOCK     RO      frequency of clk in Hz
//   0x0C         STEP      RW      sample rate * 2^32 / CLOCK, resets to 48 kHz
//   0x10         VOLUME    RW      [8:0] 0 (silent) to 256 (full), resets to 64
//   0x14         PERIOD    RW      [15:0] sample times between interrupts, 0 for none
//   0x18         STATUS    RW      [11:0] samples in the FIFO, [30] interrupt pending,
//                                  [31] the FIFO ran empty while running.
//                                  Write 1 to bit 30 or 31 to clear it.
//   0x1C         DATA      WO      [15:0] signed sample
//
// Other bits and offsets read as zero and ignore writes, but are still
// acknowledged so that a stray access cannot hang the bus. Only whole-word writes
// have an effect. A sample written to a full FIFO is lost.
// While stopped, the FIFO keeps its samples and the output is silent.

`default_nettype none

module pwm_audio_wb #(
    parameter integer CLK_HZ = 75_000_000 // Must match the frequency of clk.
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

    output wire        irq,   // Level, high until STATUS[30] is cleared.
    output wire        pwm,   // 0: drive the pin low. 1: let it float, the board pulls it up.
    output wire        amp_on
);
    localparam [31:0] ID_VALUE   = 32'h5057_4D01;
    localparam [63:0] STEP_48K   = (64'd48000 << 32) / CLK_HZ;
    localparam [8:0]  VOLUME_RST = 9'd64;

    localparam [9:0] ADR_ID     = 10'd0;
    localparam [9:0] ADR_CTRL   = 10'd1;
    localparam [9:0] ADR_CLOCK  = 10'd2;
    localparam [9:0] ADR_STEP   = 10'd3;
    localparam [9:0] ADR_VOLUME = 10'd4;
    localparam [9:0] ADR_PERIOD = 10'd5;
    localparam [9:0] ADR_STATUS = 10'd6;
    localparam [9:0] ADR_DATA   = 10'd7;

    reg         run, amp, irq_enable, irq_pending, underrun;
    reg  [31:0] step;
    reg  [8:0]  volume;
    reg  [15:0] period, period_count;

    reg  signed [15:0] fifo [0:2047];
    reg  [11:0]        wptr, rptr; // The top bit tells full from empty.
    reg  signed [15:0] head;       // fifo[rptr], one cycle late...
    reg                have;       // ...and so is this: head holds a sample.
    wire [11:0]        level = wptr - rptr;

    // One acknowledge per transfer, one cycle after the request.
    wire request = wb_cyc_i && wb_stb_i && !wb_ack_o;
    wire write   = request && wb_we_i && wb_sel_i == 4'hf;
    wire push    = write && wb_adr_i == ADR_DATA && !level[11];
    wire flush   = write && wb_adr_i == ADR_CTRL && wb_dat_i[8];

    // The carry of the phase is the sample clock. The phase itself is how far the
    // output is between two samples.
    reg  [31:0] phase;
    reg         sample_tick;
    wire [32:0] phase_next = {1'b0, phase} + {1'b0, step};
    wire        pop        = sample_tick && run && have && level != 12'd0;

    reg signed [15:0] from, to;
    reg        [11:0] between; // The phase, delayed to change together with from and to.

    initial begin
        {run, amp, irq_enable, irq_pending, underrun} = 5'd0;
        step         = STEP_48K[31:0];
        volume       = VOLUME_RST;
        period       = 16'd0;
        period_count = 16'd0;
        wptr         = 12'd0;
        rptr         = 12'd0;
        phase        = 32'd0;
        sample_tick  = 1'b0;
        from         = 16'sd0;
        to           = 16'sd0;
        between      = 12'd0;
        have         = 1'b0;
        wb_ack_o     = 1'b0;
        wb_dat_o     = 32'd0;
    end

    always @(posedge clk) begin
        if (push) fifo[wptr[10:0]] <= wb_dat_i[15:0];
        head <= fifo[rptr[10:0]];
    end

    always @(posedge clk) begin
        wb_ack_o <= request;
        if (request) begin
            case (wb_adr_i)
                ADR_ID:     wb_dat_o <= ID_VALUE;
                ADR_CTRL:   wb_dat_o <= {29'd0, irq_enable, amp, run};
                ADR_CLOCK:  wb_dat_o <= CLK_HZ;
                ADR_STEP:   wb_dat_o <= step;
                ADR_VOLUME: wb_dat_o <= {23'd0, volume};
                ADR_PERIOD: wb_dat_o <= {16'd0, period};
                ADR_STATUS: wb_dat_o <= {underrun, irq_pending, 18'd0, level};
                default:    wb_dat_o <= 32'd0;
            endcase
        end
        if (write) begin
            case (wb_adr_i)
                ADR_CTRL:   {irq_enable, amp, run} <= wb_dat_i[2:0];
                ADR_STEP:   step   <= wb_dat_i;
                ADR_VOLUME: volume <= wb_dat_i[8:0] > 9'd256 ? 9'd256 : wb_dat_i[8:0];
                ADR_PERIOD: period <= wb_dat_i[15:0];
                ADR_STATUS: begin
                    if (wb_dat_i[30]) irq_pending <= 1'b0;
                    if (wb_dat_i[31]) underrun    <= 1'b0;
                end
                default: ;
            endcase
        end

        // Runs while stopped too, to bring the output back to silence.
        {sample_tick, phase} <= phase_next;
        between <= phase[31:20];
        have    <= level != 12'd0;
        if (sample_tick) begin
            from <= to;
            to   <= pop ? head : 16'sd0;
        end

        // The interrupt counts time, not samples, so it still comes after the FIFO
        // has run empty. After N interrupts, N periods have left a FIFO that had them.
        if (!run) begin
            period_count <= 16'd0;
        end else if (sample_tick) begin
            if (level == 12'd0) underrun <= 1'b1;
            if (period_count + 16'd1 >= period) begin
                period_count <= 16'd0;
                if (period != 16'd0) irq_pending <= 1'b1;
            end else begin
                period_count <= period_count + 16'd1;
            end
        end

        if (push) wptr <= wptr + 12'd1;
        if (pop)  rptr <= rptr + 12'd1;
        if (flush) begin
            wptr <= 12'd0;
            rptr <= 12'd0;
        end

        if (rst) begin
            {run, amp, irq_enable, irq_pending, underrun} <= 5'd0;
            step         <= STEP_48K[31:0];
            volume       <= VOLUME_RST;
            period       <= 16'd0;
            period_count <= 16'd0;
            wptr         <= 12'd0;
            rptr         <= 12'd0;
            phase        <= 32'd0;
            sample_tick  <= 1'b0;
            from         <= 16'sd0;
            to           <= 16'sd0;
            between      <= 12'd0;
            have         <= 1'b0;
            wb_ack_o     <= 1'b0;
            wb_dat_o     <= 32'd0;
        end
    end

    pwm_modulator modulator (
        .clk    (clk),
        .rst    (rst),
        .from   (from),
        .to     (to),
        .phase  (between),
        .volume (volume),
        .pwm    (pwm)
    );

    assign irq    = irq_pending && irq_enable;
    assign amp_on = amp;
endmodule

`default_nettype wire
