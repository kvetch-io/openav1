// The source of the register bus (reg_bus_pkg, docs/chip-registers.md, K60-277): takes the host's register writes one by one and
// sends each to every part, dec_host's own registers included, in one word that passes the same two registers everywhere.
//   clock t      take: the write leaves the AXI registers, its response goes out
//         t + 1  bus (the clock for the wires across the die)
//         t + 2  q here, and in every reg_tap: the write is done in this clock
//         t + 3  the registers have it; a start pulse is there
//         t + 4  what a start clears or raises has moved (STATUS, ERR, the parts' busy)
//         t + 5  prev_open has it
// Two rules make the order enough:
//   - a START is taken only when nothing is on the way (idle). So it is decided here, on what every earlier write has left behind,
//     and each part has had all of its registers for two clocks when the start arrives
//   - only the starts that count are sent. A tile, a frame or a save that is refused (format or size, the frame before has not left, a tile without a frame or
//     beside a tile row that runs, a load beside a load, a projection or a tile row) has its bit 0 on the bus: no part ever sees it. dec_host alone gets the bits as written and the reasons (st_*), for STATUS and ERR
// A read waits for idle as well, so it never shows the time before a write that was answered.
module reg_bus_src
    import reg_bus_pkg::*;
(
    input  logic        clk,
    input  logic        aresetn,
    input  logic        req,                 // a write stands ready and its response has a place
    input  logic [9:0]  a,                   // word address
    input  logic [31:0] d,
    input  logic [3:0]  be,
    output logic        take,
    input  logic        hs_busy,             // a CDF row moves between DEF_DATA and the engines
    input  logic        fmt_bad,             // the header has a sample depth, a size or a format this build does not decode
    input  logic        prev_open,           // the frame before has not left
    input  logic        closed,              // ERR bit 13: the last frame start was refused
    input  logic        no_frame,            // no frame runs: a tile must not start (K60-298)
    input  logic        row_on,              // a tile row runs: no second one may start
    input  logic        ld_on,               // a load, a projection or a tile row runs: no load may start
    output reg_bus_t    bus,
    output reg_bus_t    q,                   // what dec_host's own registers take
    output logic [7:0]  st_raw,              // with q, when it is a START: its bits as written
    output logic        st_fmt, st_open, st_none, st_row, st_ld, // and why it may not count (st_none, st_row: a tile start; st_ld: a load)
    output logic        idle                 // nothing is on the way
);
    localparam logic [9:0] A_START = 10'h003, A_DEF = 10'h00B;
    logic [2:0] n;                           // clocks until the last write is through
    logic       def_way;                     // it was a DEF_ADDR: the row's words must not be written again before the row has left
    logic       shut;
    logic [7:0] ok;
    logic       none;                        // it asks for a tile, and neither runs a frame nor starts one with it; behind a refused frame that refusal stands
    logic       row2, ld2;                   // a tile while a tile row runs: its queues would be emptied under the engines; a load while one runs, or the tiles that read what it writes
    logic [7:0] raw1; logic fmt1, open1, none1, row1, ld1;
    assign idle = (n == 3'd0);
    assign take = req && !hs_busy && !(def_way && !idle) && !(a == A_START && !idle);
    assign shut = d[1] ? prev_open : closed;
    assign none = d[0] && !d[1] && no_frame && !closed;
    assign row2 = d[0] && row_on;
    assign ld2  = d[6] && ld_on;
    assign ok   = {d[7] && !fmt_bad, d[6] && !fmt_bad && !ld2, 4'd0, d[1] && !fmt_bad && !shut, d[0] && !fmt_bad && !shut && !none && !row2};
    always_ff @(posedge clk) begin
        if (!aresetn) begin n <= 3'd0; def_way <= 1'b0; end
        else if (take) begin n <= 3'd4; def_way <= (a == A_DEF); end
        else if (!idle) n <= n - 3'd1;
        bus  <= '{rstn: aresetn, v: take && aresetn, a: a, be: be, d: (a == A_START) ? {24'd0, ok} : d};
        raw1 <= d[7:0]; fmt1 <= fmt_bad; open1 <= prev_open; none1 <= none; row1 <= row2; ld1 <= ld2;
        q    <= bus;
        if (!aresetn) q.v <= 1'b0;
        st_raw <= raw1; st_fmt <= fmt1; st_open <= open1; st_none <= none1; st_row <= row1; st_ld <= ld1;
    end
endmodule
