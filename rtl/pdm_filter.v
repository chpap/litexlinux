// Clocks a PDM microphone and turns its 1-bit stream into signed 16-bit samples,
// with a 4th order CIC filter that keeps one sample in 128.
//
// All ones gives full scale. The samples keep the microphone's DC offset.

`default_nettype none

module pdm_filter #(
    parameter integer CLK_DIV = 32 // clk cycles per pdm_clk, even, 8 or more.
) (
    input  wire               clk,
    input  wire               rst, // Synchronous, active high. Stops pdm_clk.

    output reg                pdm_clk,
    input  wire               pdm_data, // Asynchronous, valid at the rising edge of pdm_clk.

    output reg                sample_valid, // One cycle per sample.
    output reg signed [15:0]  sample
);
    // The gain is 128**4 = 2**28, so +-1 at the input needs 30 bits. Overflow in
    // the integrators is harmless, because the combs subtract it again.
    localparam integer W     = 30;
    localparam integer HALF  = CLK_DIV / 2;
    localparam integer DIV_W = $clog2(HALF);

    reg  [DIV_W-1:0] div;
    reg  [1:0]       sync;
    wire             half_done = div == HALF[DIV_W-1:0] - 1'b1;
    wire             take      = half_done && !pdm_clk; // The rising edge.

    // Integrators run at the PDM rate, one step behind each other.
    reg signed [W-1:0] i1, i2, i3, i4;
    wire signed [W-1:0] bit_value = sync[1] ? {{(W-1){1'b0}}, 1'b1} : {W{1'b1}};

    // Combs run once per sample, one stage per clock.
    reg        [6:0]   count;
    reg        [4:0]   step;
    reg signed [W-1:0] c0, c1, c2, c3, c4, d1, d2, d3, d4;

    // Drop 13 bits, and clip the single value that does not fit.
    wire signed [W-14:0] scaled = c4[W-1:13];
    wire _unused = &{1'b0, c4[12:0]};
    localparam signed [W-14:0] MAX = 32767;

    initial begin
        pdm_clk      = 1'b0;
        sample_valid = 1'b0;
        sample       = 16'sd0;
    end

    always @(posedge clk) begin
        sync         <= {sync[0], pdm_data};
        sample_valid <= 1'b0;

        div <= half_done ? {DIV_W{1'b0}} : div + 1'b1;
        if (half_done) pdm_clk <= !pdm_clk;

        step <= {step[3:0], take && count == 7'd127};
        if (take) begin
            count <= count + 7'd1;
            i1 <= i1 + bit_value;
            i2 <= i2 + i1;
            i3 <= i3 + i2;
            i4 <= i4 + i3;
            if (count == 7'd127) c0 <= i4;
        end

        if (step[0]) begin c1 <= c0 - d1; d1 <= c0; end
        if (step[1]) begin c2 <= c1 - d2; d2 <= c1; end
        if (step[2]) begin c3 <= c2 - d3; d3 <= c2; end
        if (step[3]) begin c4 <= c3 - d4; d4 <= c3; end
        if (step[4]) begin
            sample       <= scaled > MAX ? MAX[15:0] : scaled[15:0];
            sample_valid <= 1'b1;
        end

        if (rst) begin
            div          <= {DIV_W{1'b0}};
            pdm_clk      <= 1'b0;
            count        <= 7'd0;
            step         <= 5'd0;
            sample_valid <= 1'b0;
            sample       <= 16'sd0;
            {i1, i2, i3, i4}         <= {(4*W){1'b0}};
            {c0, c1, c2, c3, c4}     <= {(5*W){1'b0}};
            {d1, d2, d3, d4}         <= {(4*W){1'b0}};
        end
    end
endmodule

`default_nettype wire
