// Multiplexed 7-segment scanner with PWM brightness.
//
// Each digit owns one time slot of BLANK_STEPS + 256 steps:
//
//   | blank (all off) | lit for `brightness` steps | off until slot end |
//
// The blank period gives the previous digit's anode transistor time to turn
// off before the next pattern appears, which prevents ghosting. The pattern
// and brightness are sampled once per slot, so a register write never changes
// a digit while it is lit.

`default_nettype none

module sevenseg_scan #(
    parameter integer CLK_HZ         = 75_000_000,
    parameter integer DIGIT_HZ       = 1000, // Slots per second; full refresh is DIGIT_HZ/NUM_DIGITS.
    parameter integer NUM_DIGITS     = 8,    // 1 to 8.
    parameter integer BLANK_STEPS    = 8,    // Dark steps before each digit, at least 1.
    parameter [0:0]   SEG_ACTIVE_LOW = 1'b1,
    parameter [0:0]   AN_ACTIVE_LOW  = 1'b1
) (
    input  wire                  clk,
    input  wire                  rst,        // Synchronous, active high.
    input  wire                  enable,
    input  wire [7:0]            brightness, // 0 is dark, 255 is brightest.
    input  wire [63:0]           patterns,   // Digit n is [8*n+7:8*n], ordered {dp,g,f,e,d,c,b,a}, 1 is lit.
    output reg  [7:0]            seg,        // {dp,g,f,e,d,c,b,a}
    output reg  [NUM_DIGITS-1:0] an          // an[0] is digit 0.
);
    localparam integer STEPS       = BLANK_STEPS + 256;
    localparam integer STEP_RAW    = CLK_HZ / (DIGIT_HZ * STEPS);
    localparam integer STEP_CYCLES = (STEP_RAW < 1) ? 1 : STEP_RAW;

    localparam [7:0]            SEG_OFF = {8{SEG_ACTIVE_LOW}};
    localparam [NUM_DIGITS-1:0] AN_OFF  = {NUM_DIGITS{AN_ACTIVE_LOW}};

    reg [31:0] cycle;
    reg [15:0] step;
    reg [2:0]  digit;
    reg [7:0]  pattern_q;
    reg [7:0]  brightness_q;

    wire cycle_last = (cycle == STEP_CYCLES - 1);
    wire step_last  = (step  == STEPS - 1);
    wire digit_last = (digit == NUM_DIGITS - 1);

    wire [7:0] digit_onehot = 8'd1 << digit;

    wire lit = enable && (step >= BLANK_STEPS) &&
               (step < BLANK_STEPS + {8'd0, brightness_q});

    // Outputs start inactive, before any reset arrives.
    initial begin
        cycle        = 32'd0;
        step         = 16'd0;
        digit        = 3'd0;
        pattern_q    = 8'd0;
        brightness_q = 8'd0;
        seg          = SEG_OFF;
        an           = AN_OFF;
    end

    always @(posedge clk) begin
        if (cycle_last) begin
            cycle <= 32'd0;
            if (step_last) begin
                step  <= 16'd0;
                digit <= digit_last ? 3'd0 : digit + 3'd1;
            end else begin
                step <= step + 16'd1;
            end
        end else begin
            cycle <= cycle + 32'd1;
        end

        if (step == 16'd0 && cycle == 32'd0) begin
            pattern_q    <= patterns[8*digit +: 8];
            brightness_q <= brightness;
        end

        seg <= (lit ? pattern_q : 8'd0) ^ SEG_OFF;
        an  <= (lit ? digit_onehot[NUM_DIGITS-1:0] : {NUM_DIGITS{1'b0}}) ^ AN_OFF;

        if (rst) begin
            cycle        <= 32'd0;
            step         <= 16'd0;
            digit        <= 3'd0;
            pattern_q    <= 8'd0;
            brightness_q <= 8'd0;
            seg          <= SEG_OFF;
            an           <= AN_OFF;
        end
    end
endmodule

`default_nettype wire
