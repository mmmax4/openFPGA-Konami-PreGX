// Metamorphic scroll/flip adaptation from decoryah/Arcade-MetamorphicForce_MiSTer
// 879420178efb2e632e140c51311f1ffe72caaa31, Copyright2026 decoryah, GPL-3.0.
//------------------------------------------------------------------------------
// K056832 tilemap layers for Gaiapolis (Konami pre-GX / GX123).
//
// Four layers of 8x8 4bpp tiles, each selecting a rectangle of pages from a
// 4x4 grid of 64x32-tile pages held in 128 KB of tile RAM. Semantics follow
// tools/render_model.py, which is pixel-exact against MAME across the
// frozen-state corpus; see docs/hardware.md section 6.
//
// Each display line is rendered into line buffers during the previous line and
// then scanned out, which decouples fetch scheduling from the pixel clock. One
// tile-row fetch serves 8 pixels. The fetch is a three-stage pipeline -- tile
// RAM (attribute and code), tile ROM (the 8-pixel row), emit -- so the two
// memories' latencies overlap each other and the emit; on the Pocket the tile
// RAM is the external SRAM and the ROM an SDRAM burst, ~5 and ~12 clocks. A
// layer then costs about max(RAM, ROM, 8) clocks per group, near 2,500
// clocks for four layers of the 6,144 a 64 us line gives at 96 MHz
// (docs/hardware.md section 11).
//
// Scroll modes: 3 (xy scroll) is what every captured frame uses and is gated;
// 0 (line scroll) and 2 (row scroll) read the per-line/per-8-line X scroll
// from the scroll page in tile RAM exactly as the model does, but no state in
// the corpus exercises them -- they are here because the chip comes out of
// reset in mode 0 and flagging that as unsupported was a false alarm.
//
// `unsupported` is raised for configurations the model has not been checked
// against, rather than rendering something plausible and wrong:
//   * global screen flip
//   * a page span of 3 (not a power of two, so the wrap cannot be a mask)
//------------------------------------------------------------------------------
`default_nettype none

module k056832_tilemap #(
    parameter int VIS_W  = 376,      // visible pixels per line
    parameter int VIS_X0 = 40,       // raster x of the first visible pixel
    parameter int LB_AW  = 9         // ceil(log2(VIS_W))
) (
    input  logic        clk,
    input  logic        reset,
    input  logic        violent,
    input logic metam,
    input logic martial, maulers,
    input  logic        mystic,       // stable profile: five planes,288px at x24

    // Begin rendering the line that is displayed next. `line` is its raster y.
    input  logic        line_start,
    input  logic [ 8:0] line,
    output logic        busy,

    // K056832 VACSET registers and the K055555 per-layer palette bases
    input  logic [15:0] regs      [32],
    input  logic [ 7:0] colorbase [4],

    // Tile RAM: 16 pages x 4096 words. Request/ack: level request, one-cycle
    // ack with the word; a request withdrawn at line_start is dropped.
    output logic        vram_req,
    output logic [15:0] vram_addr,
    input  logic        vram_ack,
    input  logic [15:0] vram_q,

    // Tile ROM: 2 MB seen as 512K x 32. rom_q[31:24] is the lowest byte of the
    // four, so pixel n of the row is rom_q[31-4n -: 4]. Request/ack so this can
    // sit behind the memory arbiter.
    output logic        rom_req,
    output logic [18:0] rom_addr,
    input  logic        rom_ack,
    input  logic [31:0] rom_q,
    input  logic  [7:0] rom_fifth,    // same row/ack as rom_q

    // Scan-out of the completed line.
    input  logic [LB_AW-1:0] px,
    output logic [11:0] pix    [4],
    output logic  [3:0] opaque,
    output logic  [1:0] category [4], // raw attribute[3:2], preserved through line RAM
    output logic [1:0] last_mix,
    output wire   [3:0] line_nonempty, // conservative scan-bank opacity summary

    output logic        unsupported
);
    // Profile settles long before any line is released. Keep the render
    // decoders local instead of driving them through the board-wide net.
    (* preserve, dont_merge *) logic render_mystic, render_violent,render_metam,render_martial,render_maulers,render_family;
    always_ff @(posedge clk) begin
        render_mystic<=mystic || martial || maulers;render_martial<=martial;render_violent<=violent;render_metam<=metam;render_maulers<=maulers;
        render_family<=mystic || violent || metam || martial || maulers;
    end
    // ------------------------------------------------------------- registers
    // flip/palette bit split, k056832_device::get_tile_info
    wire [1:0] fbits = regs[3][7:6];
    logic [2:0] sm_flips;
    logic [5:0] sm_palm1, sm_palm2;
    logic [1:0] sm_pals2;
    always_comb begin
        case (fbits)
            2'd0: begin sm_flips = 3'd6; sm_palm1 = 6'h3f; sm_pals2 = 2'd0; sm_palm2 = 6'h00; end
            2'd1: begin sm_flips = 3'd4; sm_palm1 = 6'h0f; sm_pals2 = 2'd2; sm_palm2 = 6'h30; end
            2'd2: begin sm_flips = 3'd2; sm_palm1 = 6'h03; sm_pals2 = 2'd2; sm_palm2 = 6'h3c; end
            2'd3: begin sm_flips = 3'd0; sm_palm1 = 6'h00; sm_pals2 = 2'd2; sm_palm2 = 6'h3f; end
        endcase
    end

    // gaiapolis per-layer pixel offsets (mystwarr_v.cpp, VIDEO_START gaiapols)
    localparam logic signed [9:0] OFFS_X [4] = '{ -10'sd1, 10'sd2, 10'sd4, 10'sd5 };
    localparam logic signed [9:0] OFFS_Y [4] = '{ -10'sd1, 10'sd0, 10'sd0, 10'sd0 };

    localparam logic signed [9:0] MW_OFFS_X [4] = '{-10'sd5,-10'sd3,-10'sd1,10'sd0};
    wire [LB_AW:0] render_width = render_martial ? (LB_AW+1)'(384) : render_metam ? (LB_AW+1)'(288) : render_violent ? (LB_AW+1)'(384) : render_mystic ? (LB_AW+1)'(288) : (LB_AW+1)'(VIS_W);
    wire [11:0] visible_x0 = render_martial ? 12'd32 : (render_mystic || render_metam) ? 12'd24 : 12'(VIS_X0);
    localparam logic signed [9:0] VS_OFFS_X [4] = '{-10'sd1,10'sd1,10'sd3,10'sd4};
    // Fold the profile/layer constants before the live scroll adder.
    localparam logic [11:0] GX_X_ORIGIN [4] = '{12'(VIS_X0 - int'(OFFS_X[0])), 12'(VIS_X0 - int'(OFFS_X[1])), 12'(VIS_X0 - int'(OFFS_X[2])), 12'(VIS_X0 - int'(OFFS_X[3]))};
    localparam logic [11:0] MW_X_ORIGIN [4] = '{12'(24 - int'(MW_OFFS_X[0])), 12'(24 - int'(MW_OFFS_X[1])), 12'(24 - int'(MW_OFFS_X[2])), 12'(24 - int'(MW_OFFS_X[3]))};
    localparam logic [11:0] VS_X_ORIGIN [4] = '{12'(VIS_X0 - int'(VS_OFFS_X[0])), 12'(VIS_X0 - int'(VS_OFFS_X[1])), 12'(VIS_X0 - int'(VS_OFFS_X[2])), 12'(VIS_X0 - int'(VS_OFFS_X[3]))};
    localparam logic [11:0] MW_VS_X_ORIGIN [4] = '{12'(24 - int'(VS_OFFS_X[0])), 12'(24 - int'(VS_OFFS_X[1])), 12'(24 - int'(VS_OFFS_X[2])), 12'(24 - int'(VS_OFFS_X[3]))};
    localparam logic signed[9:0] M4_OFFS_X[4]='{10'sd2,10'sd4,10'sd6,10'sd7};
    localparam logic[11:0] M4_X_ORIGIN[4]='{12'd22,12'd20,12'd18,12'd17};
    localparam logic signed[9:0] M5_OFFS_X[4]='{-10'sd6,-10'sd4,-10'sd2,-10'sd1};
    localparam logic[11:0] M5_X_ORIGIN[4]='{12'd38,12'd36,12'd34,12'd33};
    wire page_native=render_metam || render_martial || render_maulers;
    wire[8:0]line_a=render_metam ? line-9'd2 : line;
    wire flip_y=page_native && regs[0][5];
    wire signed[10:0]corr_y=regs[30][10:0];
    wire [11:0] layer_x_origin = render_martial ? layer12(M5_X_ORIGIN[0],M5_X_ORIGIN[1],M5_X_ORIGIN[2],M5_X_ORIGIN[3]) : (render_metam || render_maulers) ? layer12(M4_X_ORIGIN[0],M4_X_ORIGIN[1],M4_X_ORIGIN[2],M4_X_ORIGIN[3]) : render_violent
        ? (render_mystic ? layer12(MW_VS_X_ORIGIN[0],MW_VS_X_ORIGIN[1],MW_VS_X_ORIGIN[2],MW_VS_X_ORIGIN[3]) : layer12(VS_X_ORIGIN[0],VS_X_ORIGIN[1],VS_X_ORIGIN[2],VS_X_ORIGIN[3]))
        : (render_mystic ? layer12(MW_X_ORIGIN[0],MW_X_ORIGIN[1],MW_X_ORIGIN[2],MW_X_ORIGIN[3]) : layer12(GX_X_ORIGIN[0],GX_X_ORIGIN[1],GX_X_ORIGIN[2],GX_X_ORIGIN[3]));
    wire signed [9:0] layer_offs_x = render_martial ? layer10(M5_OFFS_X[0],M5_OFFS_X[1],M5_OFFS_X[2],M5_OFFS_X[3]) : (render_metam || render_maulers) ? layer10(M4_OFFS_X[0],M4_OFFS_X[1],M4_OFFS_X[2],M4_OFFS_X[3]) : render_violent ? layer10(VS_OFFS_X[0],VS_OFFS_X[1],VS_OFFS_X[2],VS_OFFS_X[3]) : render_mystic ? layer10(MW_OFFS_X[0],MW_OFFS_X[1],MW_OFFS_X[2],MW_OFFS_X[3]) : layer10(OFFS_X[0],OFFS_X[1],OFFS_X[2],OFFS_X[3]);
    wire signed [9:0] layer_offs_y = render_family ? 10'sd0 : layer10(OFFS_Y[0],OFFS_Y[1],OFFS_Y[2],OFFS_Y[3]);

    wire flip_global = |regs[0][5:4];

    // ---------------------------------------------------------- line buffers
    // bit 12 marks an opaque pixel; two banks, render one while scanning out
    localparam int LB_DEPTH = 1 << LB_AW;
    logic bank;
    logic [3:0] coverage [2];
    logic [1:0] complete;
    // An aborted or reset bank can retain older opaque RAM contents. Only
    // a fully produced line may certify an empty plane.
    assign line_nonempty = complete[~bank] ? coverage[~bank] : 4'hf;
    logic [14:0] lbuf0 [2][LB_DEPTH];
    logic [14:0] lbuf1 [2][LB_DEPTH];
    logic [14:0] lbuf2 [2][LB_DEPTH];
    logic [14:0] lbuf3 [2][LB_DEPTH];

    logic [14:0] rd0, rd1, rd2, rd3;
    always_ff @(posedge clk) begin
        rd0 <= lbuf0[~bank][px];
        rd1 <= lbuf1[~bank][px];
        rd2 <= lbuf2[~bank][px];
        rd3 <= lbuf3[~bank][px];
    end
    assign pix[0] = rd0[11:0];
    assign pix[1] = rd1[11:0];
    assign pix[2] = rd2[11:0];
    assign pix[3] = rd3[11:0];
    assign opaque = {rd3[12], rd2[12], rd1[12], rd0[12]};

    assign category[0] = rd0[14:13];
    assign category[1] = rd1[14:13];
    assign category[2] = rd2[14:13];
    assign category[3] = rd3[14:13];

    // ------------------------------------------------------------------- FSM
    // Layer sequencing (st) wraps three stages that run together:
    //   V  reads the group's attribute and code words from tile RAM,
    //   R  fetches the tile row from ROM,
    //   E  writes the group's pixels into the line buffer.
    // A stage hands its group on when the next one is free, in order, so the
    // line buffer sees exactly the pixel sequence a serial fetch would write.
    typedef enum logic [2:0] { S_IDLE, S_SETUP, S_SCRL, S_SCRL2, S_RUN } state_t;
    state_t st;

    logic [1:0] cur_l;
    (* preserve, dont_merge *) logic [3:0] cur_layer_onehot;
    function automatic logic [11:0] layer12(input logic [11:0] a,b,c,d);
        return ({12{cur_layer_onehot[0]}}&a)|({12{cur_layer_onehot[1]}}&b)|
               ({12{cur_layer_onehot[2]}}&c)|({12{cur_layer_onehot[3]}}&d);
    endfunction
    function automatic logic [9:0] layer10(input logic [9:0] a,b,c,d);
        return ({10{cur_layer_onehot[0]}}&a)|({10{cur_layer_onehot[1]}}&b)|
               ({10{cur_layer_onehot[2]}}&c)|({10{cur_layer_onehot[3]}}&d);
    endfunction
    logic [LB_AW-1:0] cur_x;         // E: next line-buffer x
    logic [11:0] vx;                 // E: source x of the pixel being emitted
    logic [10:0] vy;                 // source y, fixed for the line
    logic [11:0] fvx;                // V: source x of the group being fetched
    logic [LB_AW:0] fpx;             // V: first output x of that group
    logic        v_done;             // V: the layer's last group has been fetched

    typedef enum logic [2:0] { V_IDLE, V_ATTR, V_ATTRW, V_CODE, V_CODEW, V_HOLD } vst_t;
    typedef enum logic [1:0] { R_IDLE, R_REQ, R_WAIT, R_HOLD } rst_t;
    vst_t vst;
    rst_t rst;
    logic [15:0] attr_v, code_v;     // V's result
    logic  [3:0] npx_v;
    // Immutable ROM rows may recur after intervening tiles/layers. Keeping
    // eight raw rows avoids one-entry thrashing in dense Violent Storm scenes.
    // Attribute/color/category still decode independently for every tile.
    localparam int ROW_CACHE_ENTRIES = 8;
    logic [ROW_CACHE_ENTRIES-1:0] row_cache_valid;
    logic [2:0] row_cache_replace;
    (* ramstyle = "logic" *) logic [18:0] row_cache_tag [ROW_CACHE_ENTRIES];
    (* ramstyle = "MLAB, no_rw_check" *) logic [39:0] row_cache_payload [ROW_CACHE_ENTRIES];
    logic [ROW_CACHE_ENTRIES-1:0] row_cache_hits;
    logic [ROW_CACHE_ENTRIES-1:0] normal_row_hits, reversed_row_hits;
    logic [2:0] row_cache_select;
    logic [39:0] row_cache_q;
    logic row_from_cache;
    // Compare the incoming code and both row choices as it enters R_REQ.
    // Tag storage holds through that edge. Choose the mask using the live
    // flip bit in R_REQ, on the same edge as the ROM address selection.
    always_ff @(posedge clk) begin
        for (int c = 0; c < ROW_CACHE_ENTRIES; c++) begin
            normal_row_hits[c] <= row_cache_valid[c] && row_cache_tag[c] == {code_v,vy[2:0]};
            reversed_row_hits[c] <= row_cache_valid[c] && row_cache_tag[c] == {code_v,~vy[2:0]};
        end
    end
    always_comb begin
        row_cache_hits = attr_yflip ? reversed_row_hits : normal_row_hits;
        row_cache_select = '0;
        for(int c=0;c<ROW_CACHE_ENTRIES;c++) begin
            row_cache_select |= 3'(c) & {3{row_cache_hits[c]}};
        end
    end
    wire cache_rows = render_violent || render_metam || render_martial || render_maulers;
    wire row_cache_hit = cache_rows && |row_cache_hits;
    // R_REQ issues the synchronous payload read; R_HOLD hands its result
    // to E on the original cycle. Hold the read through emission stalls.
    // R_WAIT is the only writer, so no collision result is consumed.
    always_ff @(posedge clk) begin
        if (!reset && !line_start && st == S_RUN) begin
            if (rst == R_REQ && row_cache_hit) row_cache_q <= row_cache_payload[row_cache_select];
            if (rst == R_WAIT && rom_ack && cache_rows)
                row_cache_payload[row_cache_replace] <= {rom_fifth, rom_q};
        end
    end
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!reset && !line_start && st == S_RUN && rst == R_REQ && cache_rows)
            assert($onehot0(row_cache_hits)) else $fatal(1,"Duplicate tile row cache key");
    // synthesis translate_on
    logic [15:0] attr, code;         // R's copy; attr feeds the decode below
    logic  [3:0] npx_r;
    logic [31:0] rowdata_r;
    logic [7:0] fifth_r, fifth;
    logic [1:0] category_r, category_e;
    logic  [7:0] color_r;
    logic        flipx_r;
    logic        e_busy;             // E
    logic  [3:0] e_cnt;
    logic [31:0] rowdata;
    logic  [7:0] color;
    logic        flipx;   // flipy is applied at fetch time via attr_fy

    wire [4:0] ly       = 5'd8  + {3'd0, cur_l};
    wire [4:0] lx       = 5'd12 + {3'd0, cur_l};
    wire [1:0] rowstart = regs[ly][4:3];
    wire [1:0] rowspan  = regs[ly][1:0];
    wire [1:0] colstart = regs[lx][4:3];
    wire [1:0] colspan  = regs[lx][1:0];

    // page index inside the 4x4 grid, wrapping on the layer's span
    wire [1:0] page_r = rowstart + (page_native ? vy[9:8] : (vy[10:9] + {1'b0,vy[8]}));
    wire [1:0] page_c = colstart + (page_native ? fvx[10:9] : (fvx[11:10] + {1'b0,fvx[9]}));
    wire [3:0] page   = {page_r, page_c};
    // word address: page * 4096 + (ty*64 + tx) * 2
    wire [15:0] vram_base = {page, vy[7:3], fvx[8:3], 1'b0};

    // decoded from the latched attribute word, used by R
    wire [3:0] flips4    = {1'b0, sm_flips};
    // fbits chooses exactly four even/odd attribute positions. Express that
    // mux directly, retaining LIVE regs[1]/regs[3] sampling at R_REQ for both
    // ROM addressing and cache hits. No earlier flip snapshot is introduced.
    wire [3:0] attr_xchoices={attr[0],attr[2],attr[4],attr[6]};
    wire [3:0] attr_ychoices={attr[1],attr[3],attr[5],attr[7]};
    wire       attr_flip = attr_xchoices[fbits];
    // Each layer owns one pair in regs[1]. A four-way live mux exposes
    // that exact domain rather than a general 16-bit variable index/add.
    wire [3:0] layer_xflips={regs[1][6],regs[1][4],regs[1][2],regs[1][0]};
    wire [3:0] layer_yflips={regs[1][7],regs[1][5],regs[1][3],regs[1][1]};
    // The layer changes only before S_SETUP. Both VRAM handshakes then
    // precede R_REQ, so prepare its index locally without sampling the LIVE
    // flip registers earlier or adding a request/emission cycle. These two
    // local FFs remove the layer counter's wide fanout from the cache mux.
    (* preserve, dont_merge *) logic [1:0] flip_layer;
    always_ff @(posedge clk) flip_layer<=cur_l;
    // synthesis translate_off
    always_ff @(posedge clk)
        if(!reset && !line_start && st==S_RUN && rst==R_REQ && flip_layer!==cur_l)
            $fatal(1,"Tile flip layer not settled at the public ROM/cache consumer");
    // synthesis translate_on
    /* verilator lint_off UNUSEDSIGNAL */
    // NB: the shift is taken on the whole attribute word, not the low six
    // bits -- for every fbits setting except 0 the palette field pulls in
    // attr[7:6], and masking first silently drops them.
    wire [15:0] attr_shifted = attr >> sm_pals2;
    wire [5:0] attr_col6 = (attr[5:0] & sm_palm1) | (attr_shifted[5:0] & sm_palm2);
    /* verilator lint_on UNUSEDSIGNAL */
    wire [3:0] attr_color = render_mystic ? attr_col6[4:1] : attr_col6[5:2];   // the game's 4bpp tile callback drops bits 1:0
    wire attr_yflip=attr_ychoices[fbits] && (!render_family || layer_yflips[flip_layer]);
    wire [2:0] attr_fy=attr_yflip ? ~vy[2:0] : vy[2:0];

    wire [2:0] fx = flipx ? ~vx[2:0] : vx[2:0];
    wire [3:0] pixel = rowdata[31 - {fx, 2'b00} -: 4];

    wire [4:0] pixel5 = {render_mystic && fifth[3'd7-fx], pixel};
    wire [11:0] palette_pixel = render_mystic ? ({color,4'd0} + {7'd0,pixel5}) : {color,pixel};
    wire [14:0] line_pixel = {category_e, |pixel5, palette_pixel};

    // scroll for the layer being set up. Only the low bits survive the page
    // wrap, so the sum is taken at the width the wrap mask needs.
    // Modes 0/2 replace the register X scroll with a word from the scroll
    // page: page regs[0x18] (bits {4:3,1:0}), word (layer << 11 >> 1) +
    // line*2 + 1 for line scroll, + (line >> 3)*16 + 1 for row scroll.
    wire  [3:0] smsel      = {2'd0, cur_l} << 1;
    wire [1:0] scrollmode=({2{cur_layer_onehot[0]}}&regs[5][1:0])|
        ({2{cur_layer_onehot[1]}}&regs[5][3:2])|({2{cur_layer_onehot[2]}}&regs[5][5:4])|
        ({2{cur_layer_onehot[3]}}&regs[5][7:6]);
    // Pinned current K056832 uses XY for modes 1/3. Preserve the Gaia
    // historical interpretation; Mystic captures exercise mode 1 directly.
    wire xy_mode = (scrollmode == 2'd3) || (render_family && scrollmode == 2'd1);
    wire  [3:0] scrollbank = {regs[24][4:3], regs[24][1:0]};
    // word index inside the scroll page: layer*1024, then line*2+1 (mode 0)
    // or (line/8)*16+1 (mode 2)
    wire [11:0] old_ls_word = {cur_l, 10'd0}
                        + (scrollmode[1] ? {2'd0, line[8:3], 4'd1} : {2'd0, line, 1'b1});
    wire [15:0] scroll_vram_addr = {scrollbank, page_native ? m4_ls_word : old_ls_word};
    logic [15:0] scroll_word;
    wire [15:0] layer_scroll_x=({16{cur_layer_onehot[0]}}&regs[20])|
        ({16{cur_layer_onehot[1]}}&regs[21])|({16{cur_layer_onehot[2]}}&regs[22])|
        ({16{cur_layer_onehot[3]}}&regs[23]);
    wire [15:0] scroll_reg=xy_mode ? layer_scroll_x : scroll_word;
    /* verilator lint_off UNUSEDSIGNAL */
    wire [4:0] sx_i = 5'd20 + {3'd0, cur_l};
    wire [4:0] sy_i = 5'd16 + {3'd0, cur_l};
    wire signed [16:0] scroll_x = $signed({scroll_reg[15], scroll_reg})
                                - $signed({{7{layer_offs_x[9]}},layer_offs_x});
    // Metam's flip correction and the legacy layer offset are mutually
    // exclusive: layer_offs_y is zero whenever flip_y can be set. Select the
    // correction before the live register adder, including parameter overrides.
    // Evaluate both live-register branches before the global flip select.
    // No register snapshot/cycle is introduced: flip_y selects final results
    // instead of traversing the carry-save and carry-propagating adders.
    wire signed [16:0] y_adjust_n=-$signed({{7{layer_offs_y[9]}},layer_offs_y});
    wire signed [16:0] y_adjust_f=17'($signed(corr_y));
    wire signed [16:0] scroll_y_n=$signed({regs[sy_i][15],regs[sy_i]})+y_adjust_n;
    wire signed [16:0] scroll_y_f=$signed({regs[sy_i][15],regs[sy_i]})+y_adjust_f;
    wire [11:0] wrap_x = ({10'd0, colspan} + 12'd1) << 9;
    wire [10:0] wrap_y = ({ 9'd0, rowspan} + 11'd1) << 8;
    /* verilator lint_on UNUSEDSIGNAL */
    wire [11:0] vx0 = scroll_reg[11:0] + layer_x_origin;
    // ls_n* is selected only with flip_y=0; ls_f2 only with flip_y=1.
    wire[8:0]ls_sum=scroll_y_n[8:0]+line_a;
    wire[9:0]ls_n0={ls_sum,1'b1},ls_n2={ls_sum[8:3],3'd0,1'b1};
    wire[8:0]ls_f0v=9'd255-line_a;
    wire[9:0]ls_f0={ls_f0v,1'b1};
    wire[9:0]ls_sum2={1'b0,line_a}+{7'd0,scroll_y_f[2:0]};
    wire[9:0]ls_f2=(10'd496-{ls_sum2[8:3],4'd0})|10'd1;
    // Flipped multi-page scroll and page clipping must use the same origin.
    // MAME8614f45f (R. Belmont): viewport-center correction is +14 for
    // Martial (Y23..246), -2 for Metamorphic (Y15..238). Mask row-scroll
    // below only after applying that correction. Single-page cases stay put.
    wire[8:0]ls_rho=y_sum[8:0];
    wire[9:0]ls_fm0={ls_rho,1'b1},ls_fm2={ls_rho[8:3],3'd0,1'b1};
    wire[9:0]ls_idx=flip_y ? (rowspan!=0 ? (scrollmode[1] ? ls_fm2 : ls_fm0) : (scrollmode[1] ? ls_f2 : ls_f0)) : (scrollmode[1] ? ls_n2 : ls_n0);
    wire[11:0]m4_ls_word={cur_l,10'd0}+{2'd0,ls_idx};
    // Only low11bits reach the page mask. Compress the three operands before
    // propagating carry: the late layer mux must not traverse scrollY and
    // raster adders in series. The flipped page origin adds E-256 to
    // -line_a-1 (E=visible top+bottom+1). The separate per-page low-byte
    // flip expression stays unchanged, modulo256.
    function automatic [10:0] sum_y3(input logic [10:0] a,b,c);
        logic [10:0] saved_sum,saved_carry;
        saved_sum=a^b^c;
        saved_carry=((a&b)|(a&c)|(b&c))<<1;
        return saved_sum+saved_carry;
    endfunction
    // Keep the late raster operand out of the first reduction. Fold the
    // viewport origin into carry-save logic instead of placing another
    // carry-propagating subtraction between the raster mux and final adder.
    function automatic [10:0] sum_y4(input logic [10:0] a,b,c,d);
        logic [10:0] first_sum,first_carry,final_sum,final_carry;
        first_sum=a^b^d;
        first_carry=((a&b)|(a&d)|(b&d))<<1;
        final_sum=first_sum^first_carry^c;
        final_carry=((first_sum&first_carry)|(first_sum&c)|(first_carry&c))<<1;
        return final_sum+final_carry;
    endfunction
    wire [10:0] y_register=regs[sy_i][10:0];
    wire [10:0] y_sum_n=sum_y3(y_register,y_adjust_n[10:0],{2'd0,line_a});
    wire [10:0] y_sum_f=sum_y4(y_register,y_adjust_f[10:0],~{2'd0,line_a},
                              render_martial ? 11'd14 : render_maulers ? 11'd2 : 11'd2046);
    wire [10:0] y_sum=flip_y ? y_sum_f : y_sum_n;
    wire [7:0] u_f=8'(sum_y3(y_register,y_adjust_f[10:0],(render_martial ? 11'd269 : render_maulers ? 11'd257 : 11'd253)-{2'd0,line_a}));
    wire [10:0] vy0=flip_y ? {1'b0,y_sum[9:8],u_f} : y_sum;

    // pixels the group at fvx contributes: to the end of its tile, or of the line
    wire [LB_AW:0] left    = render_width - fpx;
    wire [3:0]     to_tile = 4'd8 - {1'b0, fvx[2:0]};
    wire [3:0]     npx_now = (left < (LB_AW+1)'(to_tile)) ? left[3:0] : to_tile;
    wire [LB_AW:0] fpx_next = fpx + (LB_AW+1)'(npx_now);

    // stage handovers
    wire v_to_r = (vst == V_HOLD) && (rst == R_IDLE);
    wire r_to_e = (rst == R_HOLD) && !e_busy;
    wire layer_done = v_done && (vst == V_IDLE) && (rst == R_IDLE) && !e_busy;

    always_ff @(posedge clk) begin
        if (reset) begin
            complete <= 2'b00;
            coverage[0] <= 4'd0;
            coverage[1] <= 4'd0;
        end else if (line_start) begin
            // The main state machine swaps bank on normal and aborted starts.
            complete[~bank] <= 1'b0;
            coverage[~bank] <= 4'd0;
        end else if (st == S_RUN) begin
            if (!r_to_e && e_busy && line_pixel[12]) coverage[bank][cur_l] <= 1'b1;
            if (layer_done && cur_l == 2'd3) complete[bank] <= 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            last_mix<=2'd0;row_cache_valid<='0;row_cache_replace<=3'd0;
            st <= S_IDLE; busy <= 1'b0; bank <= 1'b0;
            rom_req <= 1'b0; vram_req <= 1'b0; unsupported <= 1'b0; cur_l<=2'd0;cur_layer_onehot<=4'b0001;
            vst <= V_IDLE; rst <= R_IDLE; e_busy <= 1'b0; v_done <= 1'b0;
        end else if (line_start && st != S_IDLE) begin
            // the previous line overran its budget: abandon it and start this
            // one, as the hardware would -- whatever was drawn is what shows
            bank <= ~bank; busy <= 1'b1;
            rom_req <= 1'b0; vram_req <= 1'b0; cur_l<=2'd0;cur_layer_onehot<=4'b0001; st <= S_SETUP;
            vst <= V_IDLE; rst <= R_IDLE; e_busy <= 1'b0; v_done <= 1'b0;
        end else begin
            case (st)
                S_IDLE: begin
                    busy <= 1'b0;
                    if (line_start) begin
                        bank  <= ~bank;
                        busy  <= 1'b1;
                        cur_l<=2'd0;cur_layer_onehot<=4'b0001;
                        st    <= S_SETUP;
                        if (page_native ? regs[0][4] : flip_global) unsupported <= 1'b1;
                    end
                end

                S_SETUP: begin
                    cur_x <= '0;
                    if (colspan == 2'd2 || rowspan == 2'd2) unsupported <= 1'b1;
                    if (xy_mode) begin
                        vx  <= vx0 & (wrap_x - 12'd1);
                        fvx <= vx0 & (wrap_x - 12'd1);
                        vy  <= vy0 & (wrap_y - 11'd1);
                        fpx <= '0; v_done <= 1'b0; vst <= V_ATTR;
                        st  <= S_RUN;
                    end else begin
                        vram_addr <= scroll_vram_addr;   // line/row scroll word
                        vram_req  <= 1'b1;
                        st <= S_SCRL;
                    end
                end
                S_SCRL: if (vram_ack) begin
                    scroll_word <= vram_q; vram_req <= 1'b0; st <= S_SCRL2;
                end
                S_SCRL2: begin
                    vx  <= vx0 & (wrap_x - 12'd1);
                    fvx <= vx0 & (wrap_x - 12'd1);
                    vy  <= vy0 & (wrap_y - 11'd1);
                    fpx <= '0; v_done <= 1'b0; vst <= V_ATTR;
                    st  <= S_RUN;
                end

                S_RUN: begin
                    // ---- V: tile RAM, attribute then code
                    case (vst)
                        V_ATTR:  begin vram_addr <= vram_base;          vram_req <= 1'b1; vst <= V_ATTRW; end
                        V_ATTRW: if (vram_ack) begin attr_v <= vram_q;  vram_req <= 1'b0; vst <= V_CODE;  end
                        V_CODE:  begin vram_addr <= vram_base | 16'd1;  vram_req <= 1'b1; vst <= V_CODEW; end
                        V_CODEW: if (vram_ack) begin
                            code_v <= vram_q; vram_req <= 1'b0; npx_v <= npx_now; vst <= V_HOLD;
                        end
                        V_HOLD: if (v_to_r) begin
                            // fpx starts at0 and advances by min(width-fpx,
                            // to_tile), so it never exceeds width. Detect the
                            // final group before the add, rather than putting
                            // another carry chain/comparator in its control path.
                            // synthesis translate_off
                            assert(fpx<=render_width) else $fatal(1,"Tile group passed render width");
                            // synthesis translate_on
                            fpx <= fpx_next;
                            fvx <= ((fvx | 12'd7) + 12'd1) & (wrap_x - 12'd1);
                            if (left <= (LB_AW+1)'(to_tile)) begin v_done <= 1'b1; vst <= V_IDLE; end
                            else vst <= V_ATTR;
                        end
                        default: ;
                    endcase

                    // ---- R: tile ROM row
                    case (rst)
                        R_IDLE: if (v_to_r) begin
                            attr <= attr_v; code <= code_v; npx_r <= npx_v; rst <= R_REQ;
                        end
                        R_REQ: begin
                            flipx_r  <= layer_xflips[flip_layer] & attr_flip;
                            color_r  <= colorbase[cur_l] | {4'd0, attr_color};
                            if (render_violent && attr[1:0]!=2'd0) last_mix<=attr[1:0];
                            category_r <= render_violent ? attr[1:0] : render_mystic ? attr[3:2] : 2'd0;
                            rom_addr <= {code, 3'd0} + {16'd0, attr_fy};
                            row_from_cache <= row_cache_hit;
                            if (row_cache_hit) begin
                                rom_req<=1'b0;rst<=R_HOLD;
                            end else begin rom_req<=1'b1;rst<=R_WAIT;end
                        end
                        R_WAIT: if (rom_ack) begin
                            if (cache_rows) begin
                                row_cache_valid[row_cache_replace]<=1'b1;
                                row_cache_tag[row_cache_replace]<=rom_addr;
                                row_cache_replace<=row_cache_replace+3'd1;
                            end
                            rowdata_r <= rom_q; fifth_r <= rom_fifth; rom_req <= 1'b0; rst <= R_HOLD; end
                        R_HOLD: if (r_to_e) rst <= R_IDLE;
                        default: rst <= R_IDLE;
                    endcase

                    // ---- E: the group's pixels into the line buffer
                    if (r_to_e) begin
                        {fifth, rowdata} <= row_from_cache ? row_cache_q : {fifth_r, rowdata_r};
                        color <= color_r; flipx <= flipx_r; category_e <= category_r;
                        e_cnt <= npx_r; e_busy <= (npx_r != 4'd0);
                    end else if (e_busy) begin
                        case (cur_l)
                            2'd0: lbuf0[bank][cur_x] <= line_pixel;
                            2'd1: lbuf1[bank][cur_x] <= line_pixel;
                            2'd2: lbuf2[bank][cur_x] <= line_pixel;
                            2'd3: lbuf3[bank][cur_x] <= line_pixel;
                        endcase
                        vx    <= (vx + 12'd1) & (wrap_x - 12'd1);
                        cur_x <= cur_x + 1'd1;
                        e_cnt <= e_cnt - 4'd1;
                        if (e_cnt == 4'd1) e_busy <= 1'b0;
                    end

                    // ---- the layer is done when every stage has drained
                    if (layer_done) begin
                        if (cur_l == 2'd3) begin st <= S_IDLE; busy <= 1'b0; end
                        else begin cur_l<=cur_l+2'd1;cur_layer_onehot<={cur_layer_onehot[2:0],cur_layer_onehot[3]}; st <= S_SETUP; end
                    end
                end
                default: st <= S_IDLE;
            endcase
        end
    end
endmodule
