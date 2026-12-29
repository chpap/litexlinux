// Self-checking testbench: registers, bus handshake, scan timing, polarity
// and the Nexys A7 demo. Exits non-zero on failure.

`timescale 1ns/1ps
`default_nettype none

module tb_sevenseg;
    // Two clocks per PWM step keeps the run short. A slot is 264 steps.
    localparam integer STEP_CLKS = 2;
    localparam integer BLANK     = 8;
    localparam integer SLOT      = (BLANK + 256) * STEP_CLKS;
    localparam integer FRAME     = 8 * SLOT;
    localparam integer CLK_HZ    = SLOT * 1000;

    reg clk = 1'b0;
    always #5 clk = ~clk;

    reg         rst = 1'b1;
    reg  [9:0]  adr = 10'd0;
    reg  [31:0] wdat = 32'd0;
    reg  [3:0]  sel = 4'd0;
    reg         we = 1'b0, cyc = 1'b0, stb = 1'b0;
    wire [31:0] rdat, rdat4;
    wire        ack, ack4;
    wire [7:0]  seg, an, seg4, demo_seg, demo_an;
    wire [3:0]  an4;

    sevenseg_wb #(.CLK_HZ(CLK_HZ), .DIGIT_HZ(1000)) dut (
        .clk(clk), .rst(rst), .wb_adr_i(adr), .wb_dat_i(wdat), .wb_dat_o(rdat),
        .wb_sel_i(sel), .wb_we_i(we), .wb_cyc_i(cyc), .wb_stb_i(stb),
        .wb_ack_o(ack), .seg(seg), .an(an));

    // Same bus, four digits, active-high pins.
    sevenseg_wb #(.CLK_HZ(CLK_HZ), .DIGIT_HZ(1000), .NUM_DIGITS(4),
                  .SEG_ACTIVE_LOW(1'b0), .AN_ACTIVE_LOW(1'b0)) dut4 (
        .clk(clk), .rst(rst), .wb_adr_i(adr), .wb_dat_i(wdat), .wb_dat_o(rdat4),
        .wb_sel_i(sel), .wb_we_i(we), .wb_cyc_i(cyc), .wb_stb_i(stb),
        .wb_ack_o(ack4), .seg(seg4), .an(an4));

    nexys_a7_demo #(.CLK_HZ(CLK_HZ), .DIGIT_HZ(1000)) demo (
        .clk100mhz(clk), .cpu_resetn(~rst), .seg(demo_seg), .an(demo_an));

    integer errors = 0, checks = 0;

    task check(input ok, input [8*40-1:0] what);
        begin
            checks = checks + 1;
            if (ok !== 1'b1) begin
                errors = errors + 1;
                $display("FAIL at %0t: %0s", $time, what);
            end
        end
    endtask

    // ---- Wishbone master -------------------------------------------------
    task xfer(input w, input [9:0] a, input [31:0] d, input [3:0] s, output [31:0] q);
        integer waits;
        begin
            @(negedge clk);
            adr = a; wdat = d; sel = s; we = w; cyc = 1'b1; stb = 1'b1;
            waits = 0;
            @(negedge clk);
            while (!ack && waits < 20) begin waits = waits + 1; @(negedge clk); end
            check(ack && waits == 0, "ack arrives one cycle after request");
            q = rdat;
            cyc = 1'b0; stb = 1'b0; we = 1'b0;
            @(negedge clk);
            check(!ack, "ack drops after the transfer");
        end
    endtask

    reg [31:0] q;
    task wr(input [9:0] a, input [31:0] d, input [3:0] s);
        xfer(1'b1, a, d, s, q);
    endtask
    task rd(input [9:0] a, input [31:0] want, input [8*40-1:0] what);
        begin xfer(1'b0, a, 32'd0, 4'hf, q); check(q === want, what); end
    endtask

    // ---- Pin monitor, always on ------------------------------------------
    wire [7:0] on   = ~an;       // Digits lit now, as an eye would see them.
    wire [7:0] segs = ~seg;
    reg  [7:0] on_q = 8'd0, segs_q = 8'd0, last_on = 8'd0;
    integer    dark = 0;
    always @(negedge clk) begin
        if ((on & (on - 8'd1)) !== 8'd0) check(1'b0, "at most one digit lit");
        if (on != 0 && on == on_q && segs !== segs_q)
            check(1'b0, "pattern stable while a digit is lit");
        if (on == 0 && segs !== 8'd0) check(1'b0, "segments off while blanked");
        if (on != 0) begin
            if (last_on != 0 && on != last_on && dark < BLANK * STEP_CLKS)
                check(1'b0, "dark gap between digits");
            last_on = on;
            dark = 0;
        end else dark = dark + 1;
        on_q = on; segs_q = segs;
    end

    // ---- Frame measurement ----------------------------------------------
    integer    lit [0:7], lit4 [0:3];
    reg [7:0]  seen [0:7], seen4 [0:3], demo_seen [0:7];
    integer    n, k;
    task measure(input integer clocks);
        begin
            for (k = 0; k < 8; k = k + 1) begin lit[k] = 0; seen[k] = 0; demo_seen[k] = 0; end
            for (k = 0; k < 4; k = k + 1) begin lit4[k] = 0; seen4[k] = 0; end
            for (n = 0; n < clocks; n = n + 1) begin
                @(negedge clk);
                for (k = 0; k < 8; k = k + 1) begin
                    if (!an[k])      begin lit[k] = lit[k] + 1; seen[k] = ~seg; end
                    if (!demo_an[k]) demo_seen[k] = ~demo_seg;
                end
                for (k = 0; k < 4; k = k + 1)
                    if (an4[k]) begin lit4[k] = lit4[k] + 1; seen4[k] = seg4; end
            end
        end
    endtask

    task expect_level(input integer level);
        integer j;
        begin
            wr(10'd1, {16'd0, level[7:0], 8'h01}, 4'hf);
            repeat (SLOT) @(negedge clk); // Brightness applies from the next slot.
            measure(FRAME);
            for (j = 0; j < 8; j = j + 1)
                check(lit[j] == level * STEP_CLKS, "lit time matches brightness");
        end
    endtask

    integer d;
    localparam [63:0] PAT = 64'h8040_2010_0804_02ff;

    initial begin
        // Before and during reset.
        #1 check(seg === 8'hff && an === 8'hff, "pins off at power-up");
        check(seg4 === 8'h00 && an4 === 4'h0, "active-high pins off at power-up");
        repeat (4) @(negedge clk);
        rst = 1'b0;

        // Reset values.
        rd(10'd0, 32'h5353_4701, "ID");
        rd(10'd1, 32'h0000_ff00, "CTRL reset value");
        rd(10'd2, 32'd0, "DIGITS_LO reset value");
        rd(10'd3, 32'd0, "DIGITS_HI reset value");

        // Read-only, reserved and unmapped locations.
        wr(10'd0, 32'hffff_ffff, 4'hf);  rd(10'd0, 32'h5353_4701, "ID is read-only");
        wr(10'd1, 32'hffff_fffe, 4'hf);  rd(10'd1, 32'h0000_ff00, "CTRL reserved bits read zero");
        wr(10'd4, 32'hffff_ffff, 4'hf);  rd(10'd4, 32'd0, "unmapped reads zero");
        wr(10'd6, 32'hffff_ffff, 4'hf);  rd(10'd2, 32'd0, "no aliasing at 0x18");
        wr(10'h202, 32'hffff_ffff, 4'hf); rd(10'd2, 32'd0, "no aliasing at 0x808");

        // Every byte lane, one at a time and with none selected.
        for (d = 0; d < 4; d = d + 1) begin
            wr(10'd2, 32'h1122_3344, 4'hf); wr(10'd2, 32'haabb_ccdd, 4'd1 << d);
            rd(10'd2, (32'h1122_3344 & ~(32'hff << 8*d)) | (32'haabb_ccdd & (32'hff << 8*d)), "DIGITS_LO byte lane");
            wr(10'd3, 32'h5566_7788, 4'hf); wr(10'd3, 32'haabb_ccdd, 4'd1 << d);
            rd(10'd3, (32'h5566_7788 & ~(32'hff << 8*d)) | (32'haabb_ccdd & (32'hff << 8*d)), "DIGITS_HI byte lane");
        end
        wr(10'd2, 32'd0, 4'h0); rd(10'd2, 32'haa22_3344, "sel=0 writes nothing");
        wr(10'd1, 32'h0000_5501, 4'b0010); rd(10'd1, 32'h0000_5500, "CTRL brightness lane");
        wr(10'd1, 32'h0000_9901, 4'b0001); rd(10'd1, 32'h0000_5501, "CTRL enable lane");

        // cyc or stb alone is not a transfer.
        @(negedge clk); adr = 10'd2; wdat = 32'd0; sel = 4'hf; we = 1'b1; stb = 1'b1;
        repeat (3) begin @(negedge clk); check(!ack, "no ack without cyc"); end
        stb = 1'b0; cyc = 1'b1;
        repeat (3) begin @(negedge clk); check(!ack, "no ack without stb"); end
        cyc = 1'b0; we = 1'b0;
        rd(10'd2, 32'haa22_3344, "no write without cyc and stb");

        // Back-to-back transfers with cyc and stb held.
        @(negedge clk); adr = 10'd2; wdat = 32'h0102_0304; sel = 4'hf; we = 1'b1; cyc = 1'b1; stb = 1'b1;
        @(negedge clk); check(ack, "back-to-back first ack");
        adr = 10'd3; wdat = 32'h0506_0708;
        @(negedge clk); check(!ack, "one ack per transfer");
        @(negedge clk); check(ack, "back-to-back second ack");
        cyc = 1'b0; stb = 1'b0; we = 1'b0;
        rd(10'd2, 32'h0102_0304, "back-to-back first write");
        rd(10'd3, 32'h0506_0708, "back-to-back second write");

        // Scan: right pattern on each digit, equal exact lit time.
        wr(10'd2, PAT[31:0], 4'hf);
        wr(10'd3, PAT[63:32], 4'hf);
        expect_level(255);
        for (d = 0; d < 8; d = d + 1) check(seen[d] === PAT[8*d +: 8], "digit shows its own pattern");
        for (d = 0; d < 4; d = d + 1) begin
            check(seen4[d] === PAT[8*d +: 8], "4-digit active-high pattern");
            check(lit4[d] == 2 * 255 * STEP_CLKS, "4-digit scan is twice as often");
        end
        check(ack4 === ack && rdat4 === rdat, "both variants agree on the bus");
        expect_level(128);
        expect_level(1);
        expect_level(0);

        // Writes landing at arbitrary moments must not disturb a lit digit;
        // the pin monitor above does the checking.
        wr(10'd1, 32'h0000_ff01, 4'hf);
        for (d = 0; d < 200; d = d + 1) begin
            wr(10'd2 + {9'd0, d[0]}, $random, 4'hf);
            repeat (37) @(negedge clk);
        end

        // Disable, then reset mid-scan.
        wr(10'd1, 32'h0000_ff00, 4'hf);
        @(negedge clk);
        measure(FRAME);
        for (d = 0; d < 8; d = d + 1) check(lit[d] == 0, "dark when disabled");
        wr(10'd1, 32'h0000_ff01, 4'hf);
        repeat (SLOT + SLOT / 2) @(negedge clk);
        check(an !== 8'hff, "lit before mid-scan reset");
        rst = 1'b1; @(negedge clk);
        check(an === 8'hff && seg === 8'hff, "reset turns the pins off");
        rst = 1'b0;
        rd(10'd1, 32'h0000_ff00, "CTRL after reset");
        rd(10'd2, 32'd0, "DIGITS_LO after reset");

        // Demo top: "76543210" with the point on digit 0.
        repeat (SLOT) @(negedge clk);
        measure(FRAME);
        check({demo_seen[7], demo_seen[6], demo_seen[5], demo_seen[4]} === 32'h077d_6d66, "demo digits 7..4");
        check({demo_seen[3], demo_seen[2], demo_seen[1], demo_seen[0]} === 32'h4f5b_06bf, "demo digits 3..0");

        $display("%0d checks, %0d failures", checks, errors);
        if (errors != 0) $fatal(1, "FAILED");
        $display("PASS");
        $finish;
    end

    initial begin #20_000_000 $fatal(1, "TIMEOUT"); end
endmodule

`default_nettype wire
