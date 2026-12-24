// Wiener loop restoration (spec 7.17.4) as two line modules for the streaming filter chain (docs/filter-chain.md):
// the lane count is a parameter.
//   lr_wiener_h : one line, N output positions: 7 taps over N + 6 source samples (the caller has applied the plane
//                 and stripe rules to them) -> N intermediate values (WIW bits, signed), two clocks.
//   lr_wiener_v : N positions: 7 intermediate lines -> N samples, two clocks.
// Coefficients as the block records carry them: three signed 7-bit values c0, c1, c2 for taps 0 / 6, 1 / 5, 2 / 4;
// tap 3 is 128 - 2 (c0 + c1 + c2) (7.17.5). So the sum over the seven taps is
//     128 x3 + c0 (x0 + x6 - 2 x3) + c1 (x1 + x5 - 2 x3) + c2 (x2 + x4 - 2 x3):
// three products a position. read_lr_unit (5.11.58) can only give c0 in -5 .. 10, c1 in -23 .. 8 and c2 in -17 .. 46
// (decode_signed_subexp_with_ref_bool returns a value from its low to its high - 1), so c0 is taken as 5 bits and c1
// as 6, and tap 3 is 0 .. 218; the magnitudes of the seven taps never add up to more than 308, which gives the widths
// of the sums. A chroma unit codes no c0 (firstCoeff = 1): it is 0, and a chroma plane's build (LUMA = 0) has two products a
// position. lr_wiener_h and lr_wiener_v check the ranges, and the chroma build's c0, in simulation.
// Rounding by bit depth: InterRound0 = 3 (5 at 12 bits), InterRound1 = 11 (9).
// An intermediate value is clamped to -(1 << (bd + 6 - InterRound0)) .. (1 << (bd + 8 - InterRound0)) - 1 less the
// same offset: at most -8192 .. 24575 (10 and 12 bits).
// The coefficients are taken with the line (v_in); the bit depth is read in both stages and must not change while
// lines are inside (it is a property of the frame).
package lr_wiener_pkg;
    localparam int WIW = 16;                                 // an intermediate value of the horizontal pass, signed
    function automatic logic coef_ok(input logic [20:0] c3);
        logic signed [6:0] c0, c1, c2;
        c0 = c3[6:0]; c1 = c3[13:7]; c2 = c3[20:14];
        coef_ok = (c0 >= -7'sd5) && (c0 <= 7'sd10) && (c1 >= -7'sd23) && (c1 <= 7'sd8) && (c2 >= -7'sd17) && (c2 <= 7'sd46);
    endfunction
endpackage
