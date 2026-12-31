// Turns 16-bit samples into a pulse train with a fixed period of 256 clk cycles,
// 293 kHz at 75 MHz. The pulse is in the middle of its period: if it started at a fixed
// time, its middle would move with the sound, which distorts it.
//
// Each pulse gets its own value, on the straight line between two samples. A pulse
// has only 256 possible widths, so its rounding error is fed into the next two
// pulses (2nd order noise shaping). That moves the error above the audible range,
// where the board's low-pass filter removes it.

`default_nettype none

module pwm_modulator (
    input  wire               clk,
    input  wire               rst,
    input  wire signed [15:0] from,   // The output moves from this sample...
    input  wire signed [15:0] to,     // ...to this one...
    input  wire        [11:0] phase,  // ...as phase goes from 0 to 4095.
    input  wire        [8:0]  volume, // 0 to 256
    output reg                pwm
);
    reg [7:0] count;
    reg [7:0] width, width_next;
    wire [7:0] offset = count - (8'd128 - {1'b0, width[7:1]}); // From the start of the pulse.

    // One pipeline step per clk at the start of each pulse. The result is for the next pulse.
    reg signed [15:0] base;
    reg signed [16:0] diff;
    reg signed [12:0] frac;
    reg signed [29:0] rise;
    reg signed [15:0] value;
    reg signed [25:0] scaled;
    reg signed [17:0] wanted;       // Width of the pulse, in 1/256 clk.
    reg signed [9:0]  error1, error2; // Rounding errors of the last two pulses.

    // 15/16 of the range, which leaves room for the fed back errors: the width stays
    // between 6 and 250, so the pin always has time to rise and fall.
    wire signed [17:0] level   = {{2{scaled[23]}}, scaled[23:8]};
    wire signed [17:0] shaped  = wanted + (error1 <<< 1) - error2;
    wire signed [17:0] rounded = shaped + 18'sd128;

    initial begin
        count      = 8'd0;
        width      = 8'd128;
        width_next = 8'd128;
        pwm        = 1'b0;
        base       = 16'sd0;
        diff       = 17'sd0;
        frac       = 13'sd0;
        rise       = 30'sd0;
        value      = 16'sd0;
        scaled     = 26'sd0;
        wanted     = 18'sd32768;
        error1     = 10'sd0;
        error2     = 10'sd0;
    end

    always @(posedge clk) begin
        count <= count + 8'd1;
        pwm   <= offset < width;
        if (count == 8'd255) width <= width_next;

        case (count)
            8'd0: begin
                base <= from;
                diff <= {to[15], to} - {from[15], from};
                frac <= {1'b0, phase};
            end
            8'd1: rise   <= diff * frac;
            8'd2: value  <= base + rise[27:12]; // Between two samples, so it fits.
            8'd3: scaled <= value * $signed({1'b0, volume});
            8'd4: wanted <= 18'sd32768 + level - (level >>> 4);
            8'd5: begin
                width_next <= rounded[15:8];
                error1     <= $signed({2'b00, rounded[7:0]}) - 10'sd128;
                error2     <= error1;
                // Forget old errors in silence. They would go round forever.
                if (base == 16'sd0 && diff == 17'sd0) begin
                    error1 <= 10'sd0;
                    error2 <= 10'sd0;
                end
            end
            default: ;
        endcase

        if (rst) begin
            count      <= 8'd0;
            width      <= 8'd128;
            width_next <= 8'd128;
            pwm        <= 1'b0;
            wanted     <= 18'sd32768;
            error1     <= 10'sd0;
            error2     <= 10'sd0;
        end
    end

    wire _unused = &{1'b0, rise[29:28], rise[11:0], scaled[25:24], scaled[7:0], rounded[17:16]};
endmodule

`default_nettype wire
