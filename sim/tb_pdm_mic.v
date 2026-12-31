// Self-checking testbench for the microphone core: registers, clock, filter gain
// and FIFO. The microphone model is a 2nd order sigma-delta modulator that only
// drives its data while the clock is low, like the real one with L/R select low.

`timescale 1ns/1ps
`default_nettype none

module tb_pdm_mic;
    localparam integer CLK_HZ = 75_000_000;
    localparam real    PI     = 3.14159265358979;
    localparam integer FS     = CLK_HZ / (32 * 128);

    reg clk = 1'b0;
    always #6.667 clk = ~clk;

    reg         rst = 1'b1;
    reg  [9:0]  adr = 10'd0;
    reg  [31:0] wdat = 32'd0;
    reg         we = 1'b0, cyc = 1'b0;
    wire [31:0] rdat;
    wire        ack, mic_clk, lr_sel;
    reg         mic_data = 1'b0;

    pdm_mic_wb #(.CLK_HZ(CLK_HZ)) dut (
        .clk(clk), .rst(rst), .wb_adr_i(adr), .wb_dat_i(wdat), .wb_dat_o(rdat),
        .wb_sel_i(4'hf), .wb_we_i(we), .wb_cyc_i(cyc), .wb_stb_i(cyc),
        .wb_ack_o(ack), .mic_clk(mic_clk), .mic_data(mic_data), .mic_lr_sel(lr_sel));

    integer errors = 0, checks = 0;
    task check(input ok, input [8*48-1:0] what);
        begin
            checks = checks + 1;
            if (ok !== 1'b1) begin
                errors = errors + 1;
                $display("FAIL at %0t: %0s", $time, what);
            end
        end
    endtask

    // ---- Microphone ------------------------------------------------------
    real amp = 0.0, dc = 0.0, freq = 1000.0, phase = 0.0, s1 = 0.0, s2 = 0.0, x;
    reg  bit_now = 1'b0;
    always @(negedge mic_clk) begin
        phase = phase + 2.0 * PI * freq * 32.0 / CLK_HZ;
        if (phase > 2.0 * PI) phase = phase - 2.0 * PI;
        x  = dc + amp * $sin(phase);
        s1 = s1 + x  - (bit_now ? 1.0 : -1.0);
        s2 = s2 + s1 - (bit_now ? 1.0 : -1.0);
        bit_now = s2 >= 0.0;
        #30 mic_data = bit_now; // Output delay.
    end
    // High impedance soon after the rising edge. x would poison the filter.
    always @(posedge mic_clk) #10 mic_data = 1'bx;

    // ---- Clock -----------------------------------------------------------
    realtime last_rise = 0;
    real     period = 0;
    always @(posedge mic_clk) begin period = $realtime - last_rise; last_rise = $realtime; end

    // ---- Wishbone master -------------------------------------------------
    reg [31:0] q;
    task xfer(input w, input [9:0] a, input [31:0] d);
        begin
            @(negedge clk);
            adr = a; wdat = d; we = w; cyc = 1'b1;
            @(negedge clk);
            check(ack, "ack arrives one cycle after request");
            q = rdat;
            cyc = 1'b0; we = 1'b0;
            @(negedge clk);
            check(!ack, "ack drops after the transfer");
        end
    endtask
    task rd(input [9:0] a, input [31:0] want, input [8*48-1:0] what);
        begin xfer(1'b0, a, 32'd0); check(q === want, what); end
    endtask

    integer got, lo, hi;
    reg signed [15:0] s;
    // Read n samples and keep the range of them.
    task collect(input integer n);
        begin
            got = 0; lo = 32767; hi = -32768;
            while (got < n) begin
                xfer(1'b0, 10'd4, 32'd0);
                if (q[31]) begin
                    s = q[15:0];
                    check(q[30:16] === 15'd0 && ^q[15:0] !== 1'bx, "DATA has no stray or unknown bits");
                    if (s < lo) lo = s;
                    if (s > hi) hi = s;
                    got = got + 1;
                end else repeat (500) @(negedge clk);
            end
        end
    endtask

    integer i;
    initial begin
        repeat (4) @(negedge clk);
        rst = 1'b0;

        rd(10'd0, 32'h5044_4D01, "ID");
        rd(10'd1, 32'd0, "CTRL after reset");
        rd(10'd2, FS, "RATE");
        rd(10'd3, 32'd0, "STATUS after reset");
        rd(10'd4, 32'd0, "DATA when empty");
        rd(10'd5, 32'd0, "unused offset");
        repeat (100) @(negedge clk);
        check(mic_clk === 1'b0 && last_rise == 0, "clock stopped while disabled");
        check(lr_sel === 1'b0, "L/R select low");

        amp = 0.5;
        xfer(1'b1, 10'd1, 32'd1);
        rd(10'd1, 32'd1, "CTRL enabled");
        collect(8); // Filter and modulator settle.
        check(period > 426.0 && period < 427.5, "microphone clock is 2.34 MHz");
        collect(200);
        $display("1 kHz at half scale: %0d to %0d", lo, hi);
        check(hi > 15900 && hi < 16600 && lo < -15900 && lo > -16600, "gain at 1 kHz");

        amp = 0.001; collect(8); collect(200);
        $display("1 kHz at -60 dB: %0d to %0d", lo, hi);
        check(hi > 25 && hi < 45 && lo < -25 && lo > -45, "small signals");

        amp = 0.0; dc = -0.25; collect(8); collect(50);
        check(hi > -8300 && hi < -8100 && lo < -8100 && lo > -8300, "DC level");

        // Aliasing: a tone near the sample rate must almost vanish.
        dc = 0.0; amp = 0.5; freq = FS + 500.0; collect(8); collect(200);
        $display("tone at %0d Hz: %0d to %0d", FS + 500, lo, hi);
        check(hi < 40 && lo > -40, "tone above the sample rate");

        // Clipping: the modulator is overdriven, so its output is all ones.
        amp = 0.0; dc = 4.0; collect(12); collect(5);
        check(lo == 32767 && hi == 32767, "all ones clip at the maximum");
        dc = -4.0; s1 = 0.0; s2 = 0.0; collect(12); collect(5);
        check(lo == -32768 && hi == -32768, "all zeros give the minimum");
        dc = 0.0; s1 = 0.0; s2 = 0.0;

        // Overrun.
        #(1.0e9 * 1040 / FS);
        rd(10'd3, 32'h8000_0400, "STATUS when full");
        for (i = 0; i < 1024; i = i + 1) begin
            xfer(1'b0, 10'd4, 32'd0);
            if (q[31] !== 1'b1) check(1'b0, "full FIFO holds 1024 samples");
        end
        xfer(1'b0, 10'd3, 32'd0);
        check(q[31] && q[10:0] < 11'd20, "STATUS after draining keeps the lost flag");
        xfer(1'b1, 10'd4, 32'hffff_ffff);
        xfer(1'b1, 10'd1, 32'd0);
        rd(10'd3, 32'd0, "disabling clears STATUS");
        rd(10'd4, 32'd0, "disabling empties the FIFO");

        $display("%0d checks, %0d failures", checks, errors);
        if (errors != 0) $fatal(1, "FAIL");
        $display("PASS");
        $finish;
    end
endmodule

`default_nettype wire
