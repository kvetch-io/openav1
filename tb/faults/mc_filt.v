  // What recon_top gives (its run queue and the instance u_mc). A run starts only while h_ready is high (run_go), and no more than four live
  wire [6:0] up = 7'd1 << 3'd6;
  wire dim = (w == 7'd2 || w == 7'd4 || w == 7'd8 || w == 7'd16 || w == 7'd32 || w == up) && (h == 7'd2 || h == 7'd4 || h == 7'd8 || h == 7'd16 || h == 7'd32 || h == up);
  // steps of 1/16 to 2 (5.9.7: 2 x the picture at most, 16 x smaller), units of 32 x 32 at most when scaled; an unscaled position has only a phase
  wire flat = x_step == 12'd1024 && y_step == 12'd1024;
  wire steps = x_step >= 12'd64 && x_step <= 12'd2048 && y_step >= 12'd64 && y_step <= 12'd2048 && (flat || (w <= 7'd32 && h <= 7'd32))
            && (!flat || (x_frac0[5:0] == 6'd32 && y_frac0[5:0] == 6'd32));
  wire trims = trim == 2'd0 || (flat && !warp && !(trim[0] && x_frac0[9:6] != 4'd0) && !(trim[1] && y_frac0[9:6] != 4'd0));
  // the shear is in steps of 64 (7.11.3.6, WARP_PARAM_REDUCE_BITS)
  wire shear = w_alpha[5:0] == 6'd0 && w_beta[5:0] == 6'd0 && w_gamma[5:0] == 6'd0 && w_delta[5:0] == 6'd0;
  wire kind = (bit_depth == 4'd8 || bit_depth == 4'd10) && mode <= 3'd4 && {1'b0, wt0} + {1'b0, wt1} == 6'd16 && !(wide && !direct);
  // the writer: rows and words of the patch; several words only from a multiple of four, within the octet (ref_fetch, HW8)
  wire wr = patch_row <= 7'd71 && {1'b0, patch_w4} + {3'd0, patch_n} <= 6'd17 && (patch_n == 3'd0 || patch_w4[1:0] == 2'd0) && {1'b0, patch_w4[2:0]} + {1'b0, patch_n} <= 4'd7;
  assign ok = (!start || (h_ready && dim && steps && trims && shear && kind)) && (!patch_we || wr);
  assign see_done_tag = done ? done_tag : 2'd0; assign see_h_seq = h_chase ? h_seq : 3'd0;
  assign see_out_tag = out_valid ? out_tag : 2'd0; assign see_out_x = out_valid ? out_x : 7'd0; assign see_out_y = out_valid ? out_y : 7'd0;
  assign see_out_mask = out_valid ? out_mask : 4'd0; assign see_out_n = (out_valid && out_wide) ? out_n : 2'd0;
  // the unblended pair counts for a run of mode 4, which the ports do not say: with every word, then
  assign see_out_pair = out_valid ? out_pair : 136'd0;
  genvar i; generate for (i = 0; i < 4; i = i + 1) begin : g_o
    assign see_out_pix4[40 * 0 + 10 * i +: 10] = (out_valid && out_mask[i]) ? out_pix4[10 * i +: 10] : 10'd0;
    assign see_out_pix16[40 * i +: 40] = (out_valid && out_wide && out_n >= i) ? out_pix16[40 * i +: 40] : 40'd0;
  end endgenerate
  assign see_out_pix4_b = out_valid_b ? out_pix4_b : 40'd0;
