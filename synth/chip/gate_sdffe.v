// for `clockgate` (bin/chip_synth.sh --clock-gates): it takes flip-flops with an enable and leaves those whose synchronous
// reset wins over the enable (if (rst) .. else if (en) ..) with their muxes, without a word. Here the reset goes into the
// data and into the enable, so that a gate clocks them in reset too. (Gate cells, not operators: nothing maps those after this.)
module \$_SDFFE_PP0P_ (input D, C, R, E, output Q);
    wire n, d, e;
    \$_NOT_ i (.A(R), .Y(n)); \$_AND_ a (.A(D), .B(n), .Y(d)); \$_OR_ o (.A(E), .B(R), .Y(e));
    \$_DFFE_PP_ _TECHMAP_REPLACE_ (.D(d), .C(C), .E(e), .Q(Q));
endmodule
module \$_SDFFE_PP1P_ (input D, C, R, E, output Q);
    wire d, e;
    \$_OR_ a (.A(D), .B(R), .Y(d)); \$_OR_ o (.A(E), .B(R), .Y(e));
    \$_DFFE_PP_ _TECHMAP_REPLACE_ (.D(d), .C(C), .E(e), .Q(Q));
endmodule
