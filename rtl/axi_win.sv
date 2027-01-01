// Address windows for every bus master of the decoder (AV1-33, docs/chip-top.md): one for the three read channels, one for the two write channels,
// each a first and a last page of 4 KB. dec_host's bursts never cross 4 KB (it checks that itself), so a burst lies in one page.
//
// A burst outside goes to the window's first page, to the same place in it. A write has all its strobes at 0. Every handshake ends as ever, so
// nothing waits and nothing has to be thrown away; the picture is wrong, and `err` says so until it is cleared: [0] a read, [1] a write.
//
// Registers (a: word): 0 RD_LO, 1 RD_HI, 2 WR_LO, 3 WR_HI: pages, address bits 39:12. 4 CTL: bit 0 the read window is on, 1 the write window is on,
// 2 locked: 0 to 4 take no write until reset. 5 ERR: as `err`, a 1 clears. All are 0 after reset, so the windows are off.
// Registers 0 to 4 take a write only while `idle` is 1, or an address on offer would change; the host waits for that (openav1_ip), and a write
// that is refused does nothing and sets `no`. A write needs all four byte strobes.
//
// Beats and addresses. A beat must know whether its burst was turned away. The answer is kept from the clock in which the address is first offered,
// for up to 8 bursts; a beat that comes before its address waits for the address to be offered, not for it to be taken: a memory may take the
// beat first.
module axi_win (
    input  logic              clk,
    input  logic              rstn,
    input  logic              idle,                          // nothing of the decoder is on the bus
    // registers
    input  logic              we,
    input  logic [2:0]        a,                             // for write and read
    input  logic [3:0]        be,
    input  logic [31:0]       d,
    output logic              no,                            // with we: this write does nothing
    output logic [31:0]       q,                             // register a, in the same clock
    output logic [1:0]        err,
    // read addresses: luma references, chroma references, state and tiles; the handshake goes past this module
    input  logic [2:0]        ar_v,
    input  logic [2:0][39:0]  ar_i,
    output logic [2:0][39:0]  ar_o,
    // write addresses and the beats' handshakes: state, picture. _d the decoder's side, _m the memory's
    input  logic [1:0][39:0]  aw_i,
    output logic [1:0][39:0]  aw_o,
    input  logic [1:0]        aw_v_d,
    output logic [1:0]        aw_r_d,
    output logic [1:0]        aw_v_m,
    input  logic [1:0]        aw_r_m,
    input  logic [1:0]        w_v_d,
    input  logic [1:0]        w_last,
    output logic [1:0]        w_r_d,
    output logic [1:0]        w_v_m,
    input  logic [1:0]        w_r_m,
    output logic [1:0]        kill                           // this beat: no strobes
);
    logic [1:0][27:0] lo, hi;                                // [0] reads, [1] writes
    logic [1:0]       on;
    logic             lock;
    logic [2:0]       ar_bad;
    logic [1:0]       aw_bad;
    logic             unused_d; assign unused_d = &{1'b0, d[31:28]};
    assign no = be != 4'hF || a > 3'd5 || (a <= 3'd4 && (lock || !idle));
    always_ff @(posedge clk)
        if (!rstn) begin lo <= '0; hi <= '0; on <= '0; lock <= 1'b0; err <= '0; end
        else begin
            if (we && !no)
                case (a)
                    3'd0: lo[0] <= d[27:0];
                    3'd1: hi[0] <= d[27:0];
                    3'd2: lo[1] <= d[27:0];
                    3'd3: hi[1] <= d[27:0];
                    3'd4: {lock, on} <= d[2:0];
                    default: ;
                endcase
            err <= (err & ~((we && !no && a == 3'd5) ? d[1:0] : 2'd0)) | {|(aw_bad & aw_v_d), |(ar_bad & ar_v)};
        end
    always_comb
        case (a)
            3'd0: q = 32'(lo[0]);
            3'd1: q = 32'(hi[0]);
            3'd2: q = 32'(lo[1]);
            3'd3: q = 32'(hi[1]);
            3'd4: q = {29'd0, lock, on};
            3'd5: q = {30'd0, err};
            default: q = '0;
        endcase

    function automatic logic outside(input logic [27:0] p, input logic [27:0] l, input logic [27:0] h);
        return p < l || p > h;
    endfunction
    for (genvar i = 0; i < 3; i++) begin : g_r
        assign ar_bad[i] = on[0] && outside(ar_i[i][39:12], lo[0], hi[0]);
        assign ar_o[i]   = {ar_bad[i] ? lo[0] : ar_i[i][39:12], ar_i[i][11:0]};
    end
    for (genvar i = 0; i < 2; i++) begin : g_w
        logic [7:0] bq;                                      // turned away, burst by burst
        logic [2:0] wp, rp;
        logic [3:0] n;                                       // bursts whose last beat has not gone
        logic       seen, push, pop, known;                  // the address on offer is in bq already
        assign aw_bad[i] = on[1] && outside(aw_i[i][39:12], lo[1], hi[1]);
        assign aw_o[i]   = {aw_bad[i] ? lo[1] : aw_i[i][39:12], aw_i[i][11:0]};
        assign push      = aw_v_d[i] && !seen && !n[3];
        assign aw_v_m[i] = aw_v_d[i] && (seen || !n[3]);
        assign aw_r_d[i] = aw_r_m[i] && (seen || !n[3]);
        assign known     = n != '0 || push;
        assign kill[i]   = n != '0 ? bq[rp] : aw_bad[i];
        assign w_v_m[i]  = w_v_d[i] && known;
        assign w_r_d[i]  = w_r_m[i] && known;
        assign pop       = w_v_m[i] && w_r_m[i] && w_last[i];
        always_ff @(posedge clk) begin
            if (push) bq[wp] <= aw_bad[i];
            if (!rstn) begin wp <= '0; rp <= '0; n <= '0; seen <= 1'b0; end
            else begin
                seen <= aw_v_m[i] && !aw_r_m[i];
                wp <= wp + 3'(push); rp <= rp + 3'(pop); n <= n + 4'(push) - 4'(pop);
            end
        end
    end
endmodule
