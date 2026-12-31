// Self-checking testbench for the PWM audio core: registers, FIFO, interrupt and
// the sound itself. The sound is measured on the pwm pin: a low-pass filter like the
// board's (4th order Butterworth, 12 kHz) turns it back into a voltage, and a
// correlation with a sine and cosine tells the tone from noise and distortion.

`timescale 1ns/1ps
`default_nettype none

module tb_pwm_audio;
    localparam integer CLK_HZ = 75_000_000;
    localparam real    PI     = 3.14159265358979;

    reg clk = 1'b0;
    always #6.667 clk = ~clk;

    reg         rst = 1'b1;
    reg  [9:0]  adr = 10'd0;
    reg  [31:0] wdat = 32'd0;
    reg  [3:0]  sel = 4'hf;
    reg         we = 1'b0, cyc = 1'b0;
    wire [31:0] rdat;
    wire        ack, irq, pwm, amp_on;

    pwm_audio_wb #(.CLK_HZ(CLK_HZ)) dut (
        .clk(clk), .rst(rst), .wb_adr_i(adr), .wb_dat_i(wdat), .wb_dat_o(rdat),
        .wb_sel_i(sel), .wb_we_i(we), .wb_cyc_i(cyc), .wb_stb_i(cyc),
        .wb_ack_o(ack), .irq(irq), .pwm(pwm), .amp_on(amp_on));

    integer errors = 0, checks = 0;
    task check(input ok, input [8*56-1:0] what);
        begin
            checks = checks + 1;
            if (ok !== 1'b1) begin
                errors = errors + 1;
                $display("FAIL at %0t: %0s", $time, what);
            end
        end
    endtask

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
    task wr(input [9:0] a, input [31:0] d); xfer(1'b1, a, d); endtask
    task rd(input [9:0] a, input [31:0] want, input [8*56-1:0] what);
        begin
            xfer(1'b0, a, 32'd0);
            check(q === want, what);
            if (q !== want) $display("  read %08x, expected %08x", q, want);
        end
    endtask

    // ---- Pulses ----------------------------------------------------------
    // Width of each pulse, the range of the widths, and how far apart their middles are.
    integer high = 0, last = 0, narrow = 256, wide = 0, len = 0, middle = 0, bad_period = 0;
    reg     pwm_d = 1'b0, seen = 1'b0;
    always @(posedge clk) if (!rst) begin
        pwm_d <= pwm;
        len   = len + 1;
        if (!pwm && pwm_d) begin
            last   = high;
            middle = len - last / 2;
            if (seen && (middle < 255 || middle > 257)) bad_period = bad_period + 1;
            seen = 1'b1;
            len  = last / 2;
            if (last < narrow) narrow = last;
            if (last > wide)   wide   = last;
            high = 0;
        end
        if (pwm) high = high + 1;
    end

    // ---- Board filter ----------------------------------------------------
    // Two biquads of Q 0.541 and 1.307, integrated once per 8 clk. In units of a sample.
    // Every 8th result is kept.
    localparam integer KEEP = CLK_HZ / 100 / 64; // 10 ms
    real    a1 = 0, a2 = 0, b1 = 0, b2 = 0, in = 0, w0;
    real    kept [0:KEEP-1];
    integer tick = 0, n_kept = KEEP;
    initial w0 = 2.0 * PI * 12000.0 * 8 / CLK_HZ;
    always @(posedge clk) begin
        if (pwm) in = in + 8192.0;
        tick = tick + 1;
        if (tick % 8 == 0) begin
            in = in - 32768.0;
            a2 = a2 + w0 * (in - a1 - a2 / 0.541);
            a1 = a1 + w0 * a2;
            b2 = b2 + w0 * (a1 - b1 - b2 / 1.307);
            b1 = b1 + w0 * b2;
            in = 0.0;
        end
        if (tick % 64 == 0 && n_kept < KEEP) begin
            kept[n_kept] = b1;
            n_kept = n_kept + 1;
        end
    end

    // ---- Tone ------------------------------------------------------------
    real    amp = 0.0, tone = 1000.0, rate = 48000.0;
    integer sent = 0;
    task feed; // Fill the FIFO to 200 samples or more.
        integer n;
        begin
            xfer(1'b0, 10'd6, 32'd0);
            for (n = q[11:0]; n < 200; n = n + 1) begin
                wr(10'd7, $rtoi(32767.0 * amp * $sin(2.0 * PI * tone * sent / rate)));
                sent = sent + 1;
            end
        end
    endtask
    task play(input integer ms);
        integer n;
        for (n = 0; n < ms; n = n + 1) begin feed; #1.0e6; end
    endtask

    // Let the sound settle, then get the amplitude of the tone, and everything else
    // as RMS, over 10 ms.
    real level, noise, ss, sc, sum, sq, x, ph;
    integer k;
    task measure;
        begin
            play(3);
            n_kept = 0;
            while (n_kept < KEEP) play(1);
            ss = 0; sc = 0; sum = 0; sq = 0;
            for (k = 0; k < KEEP; k = k + 1) begin
                ph  = 2.0 * PI * tone * k * 64 / CLK_HZ;
                ss  = ss  + kept[k] * $sin(ph) * 2.0 / KEEP;
                sc  = sc  + kept[k] * $cos(ph) * 2.0 / KEEP;
                sum = sum + kept[k] / KEEP;
            end
            for (k = 0; k < KEEP; k = k + 1) begin
                ph = 2.0 * PI * tone * k * 64 / CLK_HZ;
                x  = kept[k] - sum - ss * $sin(ph) - sc * $cos(ph);
                sq = sq + x * x / KEEP;
            end
            level = $sqrt(ss * ss + sc * sc);
            noise = $sqrt(sq);
        end
    endtask
    function real db(input real r); db = 20.0 * $ln(r) / $ln(10.0); endfunction

    integer i, t0, t1;
    initial begin
        repeat (4) @(negedge clk);
        rst = 1'b0;

        rd(10'd0, 32'h5057_4D01, "ID");
        rd(10'd1, 32'd0, "CTRL after reset");
        rd(10'd2, CLK_HZ, "CLOCK");
        rd(10'd3, 32'd2748779, "STEP after reset is 48 kHz");
        rd(10'd4, 32'd64, "VOLUME after reset");
        rd(10'd5, 32'd0, "PERIOD after reset");
        rd(10'd6, 32'd0, "STATUS after reset");
        rd(10'd7, 32'd0, "DATA reads as zero");
        rd(10'd8, 32'd0, "unused offset");
        check(!amp_on && !irq, "amplifier and interrupt off after reset");
        sel = 4'h1; wr(10'd5, 32'd9); sel = 4'hf;
        rd(10'd5, 32'd0, "partial writes are ignored");
        wr(10'd4, 32'd300);
        rd(10'd4, 32'd256, "VOLUME stops at 256");
        wr(10'd1, 32'd2);
        check(amp_on, "amplifier on");
        repeat (3000) @(negedge clk);
        narrow = 256; wide = 0;
        repeat (3000) @(negedge clk);
        check(narrow == 128 && wide == 128, "silence is exactly half of each pulse");

        // FIFO
        for (i = 0; i < 2049; i = i + 1) wr(10'd7, i);
        rd(10'd6, 32'd2048, "FIFO holds 2048 and drops the rest");
        wr(10'd1, 32'd2 | 32'h100);
        rd(10'd6, 32'd0, "flush empties the FIFO");
        rd(10'd1, 32'd2, "the flush bit reads as zero");

        // Interrupts: 3 periods of 10 samples from 25 samples.
        wr(10'd5, 32'd10);
        for (i = 0; i < 25; i = i + 1) wr(10'd7, 32'd0);
        wr(10'd1, 32'd7);
        @(posedge irq); t0 = $time;
        rd(10'd6, 32'h4000_000f, "10 samples gone at the first interrupt");
        repeat (100) @(negedge clk);
        check(irq, "interrupt stays until cleared");
        wr(10'd6, 32'h4000_0000);
        check(!irq, "interrupt cleared");
        @(posedge irq); t1 = $time;
        check(t1 - t0 > 208200 && t1 - t0 < 208450, "10 samples at 48 kHz take 208 us");
        wr(10'd6, 32'h4000_0000);
        rd(10'd6, 32'd5, "20 samples gone at the second");
        @(posedge irq);
        rd(10'd6, 32'hC000_0000, "interrupt still comes when empty, with underrun");
        wr(10'd6, 32'h8000_0000);
        check(irq, "clearing underrun keeps the interrupt");
        wr(10'd1, 32'd3);
        check(!irq, "interrupt disabled");
        wr(10'd1, 32'd2);
        wr(10'd6, 32'hC000_0000);
        repeat (20000) @(negedge clk);
        rd(10'd6, 32'd0, "stopped: no more events");
        for (i = 0; i < 3; i = i + 1) wr(10'd7, 32'd0);
        repeat (20000) @(negedge clk);
        rd(10'd6, 32'd3, "stopped: the FIFO keeps its samples");
        wr(10'd1, 32'h102);
        wr(10'd5, 32'd0);

        // Sound.
        amp = 0.9; feed; wr(10'd1, 32'd3); play(1);
        narrow = 256; wide = 0;
        measure;
        $display("1 kHz at 0.9: amplitude %0.0f, noise and distortion %0.1f dB", level, db(noise * 1.4142 / level));
        check(level > 27100 && level < 28100, "gain is 15/16 at full volume"); // 0.9 * 32768 * 15/16 = 27646
        check(db(noise * 1.4142 / level) < -70.0, "noise at full level");
        check(narrow >= 6 && wide <= 250, "pulses leave time for the pin to rise and fall");
        $display("pulse widths %0d to %0d of 256", narrow, wide);

        wr(10'd4, 32'd16); measure;
        $display("volume 16: amplitude %0.0f, noise %0.1f", level, noise);
        check(level > 1690 && level < 1765, "volume 16 is 1/16");
        check(noise < 12.0, "noise at low volume");
        wr(10'd4, 32'd0); measure;
        $display("volume 0: amplitude %0.1f, noise %0.1f", level, noise);
        check(level < 1.5 && noise < 3.0, "volume 0 is silent");

        // Another rate: 8 kHz.
        wr(10'd4, 32'd256);
        wr(10'd1, 32'h102); rate = 8000.0; sent = 0; tone = 500.0; amp = 0.5;
        wr(10'd3, 32'd458130); feed; wr(10'd1, 32'd3); measure;
        $display("500 Hz at 8 kHz: amplitude %0.0f", level);
        check(level > 14600 && level < 15600, "tone at 8 kHz"); // 15359, less 1.3% from interpolation

        // Running dry ends in silence.
        amp = 0.0; #27.0e6;
        rd(10'd6, 32'h8000_0000, "ran empty");
        narrow = 256; wide = 0; repeat (3000) @(negedge clk);
        check(narrow == 128 && wide == 128, "silent when empty");
        check(bad_period == 0, "pulses are 256 clk cycles apart");
        check(^{pwm, q} !== 1'bx, "no unknown bits");

        $display("%0d checks, %0d failures", checks, errors);
        if (errors != 0) $fatal(1, "FAIL");
        $display("PASS");
        $finish;
    end
endmodule

`default_nettype wire
