//------------------------------------------------------------------------------
// K053247 sprite rasterizer for Gaiapolis.
//
// Walks the ordered object list from k053247_objlist once per display line and
// rasterizes whatever covers it into a line buffer with a per-pixel Z buffer,
// as zdrawgfxzoom32GP does. Semantics follow tools/render_model.py; the design
// notes are in docs/sprite-rasterizer.md.
//
// Only one output line is produced per pass, and tile rows tile the destination
// exactly, so at most one tile row of a sprite can cover a given line. That
// collapses the destination rectangle to a single scanline and keeps the
// per-tile cost to one ROM fetch plus a DDA.
//------------------------------------------------------------------------------
`default_nettype none

// Fold the complete row address. A retained tag stores the upper 16 bits.
function automatic logic [3:0] pregx_sprite_row_set(input logic [19:0] address);
    return address[3:0] ^ address[7:4] ^ address[11:8] ^ address[15:12] ^ address[19:16];
endfunction

function automatic logic [4:0] pregx_sprite_wide_set(input logic [19:0] address);
    return {1'b0,address[3:0]} ^ address[8:4] ^ address[14:10] ^ address[11:7];
endfunction

module k053247_draw #(
    parameter int VIS_W  = 376,
    parameter int VIS_X0 = 40,
    parameter int VIS_Y0 = 16,
    parameter int VIS_H  = 224,
    parameter int LB_AW  = 9,
    // k055673 set_config(K055673_LAYOUT_RNG, -61, -22) for gaiapolis
    parameter int DX = -61,
    parameter int DY = -22
) (
    input  logic        clk,
    input  logic        reset,
    input  logic        violent,
    input logic metam,
    input logic martial, maulers,
    input  logic        mystic,        // stable profile through render/scanout

    input  logic        line_start,
    input  logic  [8:0] line,
    output logic        busy,

    // Only a few bits of each register matter here: k46r5[1:0] is screen flip,
    // opset[6] selects the wrap size, list_q[3:2] is unused drawmode padding.
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic  [7:0] k46r5,          // k053246 register 5: screen flip
    input  logic [15:0] k46_offx,       // (regs[0] << 8) | regs[1]
    input  logic [15:0] k46_offy,       // (regs[2] << 8) | regs[3]
    input  logic [15:0] opset,          // k053247 register 0x0c
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [9:0] alpha1, alpha2, alpha3, // current K054338 value incl additive/MIXPRI
    // Optional ordered RGB consumer. Legacy line-buffer mode keeps this0.
    input logic stream_enable,
    output logic order_valid,
    output wire [7:0] order_priority,
    output wire order_deferred,
    input logic order_ready,
    output logic fragment_valid,
    input logic fragment_ready,
    output wire [LB_AW-1:0] fragment_x,
    output wire [11:0] fragment_pen,
    output wire [9:0] fragment_level,
    output wire fragment_shadow,
    output wire [1:0] fragment_table, fragment_condition,
    output wire [7:0] fragment_z, fragment_pri,
    input  logic  [7:0] colorbase,      // sprite colour base, pre-masked

    output wire   [9:0] list_idx,
    output wire   [7:0] yr_addr,        // the entry's line range from the list builder
    input wire [2:0] yr_geometry_key, // metadata from the published Y-range table
    input  logic [21:0] yr_q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] list_q,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic  [9:0] list_count,

    output wire  [10:0] ram_addr,
    input  logic [15:0] ram_q,

    // sprite ROM: address is the 16-pixel row index, code*16 + row.
    // rom_q[63:56] is the lowest byte of the eight.
    output logic        rom_req,
    output logic [19:0] rom_addr,
    input  logic        rom_ack,
    input  logic [63:0] rom_q,
    input  logic [15:0] rom_fifth,     // same ACK: left byte high, right byte low

    output logic  [9:0] zoom_addr,
    input  logic [23:0] zoom_q,
    output logic [10:0] recip_addr,
    input  logic [23:0] recip_q,

    input  logic [LB_AW-1:0] px,
    output logic        out_opaque,
    output logic [11:0] out_pen,
    output logic  [7:0] out_pri,
    output logic  [1:0] out_effect,
    output logic        out_shadow,
    output logic  [1:0] out_shtab,
    output logic  [7:0] out_shpri,      // the shadow object's priority, for the mixer

    output logic        shadow_overlap,

    // diagnostics for the frozen-state bench
    output logic [31:0] dbg_objs, dbg_rows, dbg_cols, dbg_pxw
);
    // Runtime profile is held through the full reset/reload window. Track it
    // continuously, including reset, and keep the high-fanout decoders local.
    (* preserve, dont_merge *) logic draw_mystic, draw_violent,draw_metam,draw_martial,draw_full_sprite_rom;
    (* preserve, dont_merge *) logic draw_family,draw_row_family;
    always_ff @(posedge clk) begin
        draw_mystic <= mystic || martial || maulers;draw_martial<=martial; draw_violent <= violent;draw_metam<=metam;
        draw_full_sprite_rom <= martial || maulers;
        // Same raw-profile edge as draw_*; dynamic stream_enable stays live.
        draw_family <= mystic || martial || violent || metam || maulers;
        draw_row_family <= violent || metam || martial || maulers;
    end

    // Nearly every value here is a field carved out of a 16-bit chip register
    // or a wide intermediate that is then truncated, so unused bits are the
    // normal case rather than a mistake. Waived once for the whole module
    // instead of nineteen times.
    /* verilator lint_off UNUSEDSIGNAL */

    logic signed [17:0] DXS,DYS;
    always_ff @(posedge clk) begin
        DXS <= martial ? -18'sd58 : maulers ? -18'sd42 : metam ? -18'sd51 : violent ? -18'sd62 : mystic ? -18'sd48 : 18'(DX);
        DYS <= martial ? -18'sd7 : maulers ? -18'sd22 : metam ? -18'sd24 : violent ? -18'sd23 : mystic ? -18'sd24 : 18'(DY);
    end
    // Decode directly from the raw static profile at the same edge as
    // draw_*. This preserves their original one-clock profile phase while
    // removing the late profile mux from clipping/pxoff capture enables.
    logic signed [17:0] CLS,CRS;
    always_ff @(posedge clk) begin
        CLS <= martial ? 18'sd32 : (mystic || metam || maulers) ? 18'sd24 : 18'(VIS_X0);
        CRS <= martial ? 18'sd415 : (metam || maulers) ? 18'sd311 : violent ? 18'sd423 : mystic ? 18'sd311 : 18'(VIS_X0+VIS_W-1);
    end
    logic [LB_AW-1:0] last_visible;
    always_ff @(posedge clk)
        last_visible <= martial ? LB_AW'(383) : (metam || maulers) ? LB_AW'(287) : violent ? LB_AW'(383) : mystic ? LB_AW'(287) : LB_AW'(VIS_W - 1);
    // M5 presents sourceY30..253 on the unchanged physical23..246 window.
    // Clip in logical source coordinates; preserve the physical viewport and COPY timing.
    // Keep the other profiles' parameterized clip rectangle unchanged.
    logic signed [17:0] CTS,CBS;
    always_ff @(posedge clk) begin
        CTS <= martial ? 18'sd30 : maulers ? 18'sd17 : 18'(VIS_Y0);
        CBS <= martial ? 18'sd253 : maulers ? 18'sd240 : 18'(VIS_Y0 + VIS_H - 1);
    end

    // ------------------------------------------------------------ buffers
    logic        bank;
    // The physical RAM already rounds up to this depth. A power-of-two
    // stride makes the bank a high address bit, rather than bank*VIS_W in
    // every read/write address. Only the VIS_W visible entries are used.
    localparam int LB_DEPTH = 1 << LB_AW;
    logic [17:0] solid [2][LB_DEPTH];   // {opaque, palette12, priority_code3, effect2}
    logic [10:0] shade [2][LB_DEPTH];   // {flag, table[1:0], priority[7:0]}
    logic [15:0] zbuf  [LB_DEPTH]; // opaqueZ low8, Martial alphaZ high8
    logic [15:0] szbuf [LB_DEPTH];         // {z, priority}

    logic [17:0] rd_solid;
    logic [10:0] rd_shade;
    always_ff @(posedge clk) begin
        rd_solid <= solid[~bank][px];
        rd_shade <= shade[~bank][px];
    end
    assign out_opaque = rd_solid[17];
    assign out_pen    = rd_solid[16:5];
    assign out_pri    = {rd_solid[4:2], 5'd0};
    assign out_effect = rd_solid[1:0];
    assign out_shadow = rd_shade[10];
    assign out_shtab  = rd_shade[9:8];
    assign out_shpri  = rd_shade[7:0];

    function automatic logic [5:0] xoffset(input logic [2:0] i);
        case (i)
            3'd0: return 6'd0;  3'd1: return 6'd1;  3'd2: return 6'd4;  3'd3: return 6'd5;
            3'd4: return 6'd16; 3'd5: return 6'd17; 3'd6: return 6'd20; default: return 6'd21;
        endcase
    endfunction
    function automatic logic [5:0] yoffset(input logic [2:0] i);
        case (i)
            3'd0: return 6'd0;  3'd1: return 6'd2;  3'd2: return 6'd8;  3'd3: return 6'd10;
            3'd4: return 6'd32; 3'd5: return 6'd34; 3'd6: return 6'd40; default: return 6'd42;
        endcase
    endfunction

    typedef enum logic [5:0] {
        D_IDLE, D_CLR, D_OBJ, D_OBJW,
        D_R0, D_R1, D_R2, D_R3, D_R4, D_R5, D_R6, D_LAT,
        D_ZY, D_ZYW, D_ZY2, D_ZXW, D_ZX2, D_GEOM, D_GEOM2,
        D_TY, D_TYC, D_SY1, D_SY2, D_SY3, D_SY4,
        D_TX, D_TXC, D_SX1, D_SX2, D_SX2B, D_SX3, D_ROWW, D_PIX,
        D_NEXTTX, D_NEXTOBJ, D_ZY_FAST
    } state_t;
    state_t st;

    logic  [9:0] obj_i;
    logic  [7:0] ent, zcode, opri;
    logic  [3:0] drawmode;
    logic  [1:0] shtab;
    logic [1:0] shadow_condition;
    logic [9:0] object_level;
    logic [15:0] w0, w1, w2, w3, w4, w5, w6;
    logic [23:0] zoomx, zoomy;
    logic  [9:0] scalex, scaley;
    logic        nozoom;
    logic signed [17:0] sy, sx;
    // Wrapped origins minus unsigned14-bit zoom halves fit signed16.
    // Store only these proven bits; retain signed18 views for all arithmetic.
    logic signed [15:0] ox_store, oy_store;
    wire signed [17:0] ox = 18'($signed(ox_store));
    wire signed [17:0] oy = 18'($signed(oy_store));
    // Only admitted, clipped spans are consumed. Actual profile bounds are
    // nonnegative and <=423. Preserve the original generic signed contract
    // for custom viewports outside the nine-bit positive domain.
    localparam int CLIP_STORE_BITS = (VIS_X0>=0 && VIS_X0<=511 &&
                                      VIS_W>=1 && VIS_W<=512-VIS_X0) ? 9 : 18;
    localparam bit INDEXED_PIXELS = CLIP_STORE_BITS==9 && LB_AW>=9;
    logic [CLIP_STORE_BITS-1:0] pxl_store;
    logic [8:0] last_lbi;
    logic signed [17:0] pxr_fallback,cur_px_fallback;
    wire signed [17:0] pxl = CLIP_STORE_BITS==18 ? 18'($signed(pxl_store)) : 18'($unsigned(pxl_store));
    // During pixel admission cur_px=CLS+lbi; keep the independent old
    // coordinate counters only for custom rectangles/index widths.
    wire signed [17:0] pxr = INDEXED_PIXELS ? CLS+18'($unsigned(last_lbi)) : pxr_fallback;
    wire signed [17:0] cur_px = INDEXED_PIXELS ? CLS+18'($unsigned(lbi)) : cur_px_fallback;
    logic  [3:0] width, height;
    logic  [2:0] ty, tx_current, xa, ya;
    wire   [2:0] tx;
    // Keep the half-pixel rounding bias in the accumulators. The same
    // addition advances the column and supplies its rounded far edge.
    logic [26:0] yacc, xacc;
    logic [23:0] stride_x, stride_y;
    logic [12:0] zh, zw;
    logic [31:0] ddax;
    logic  [7:0] color;
    logic        flipx, flipy, mirrorx, mirrory, fx, fy;
    logic [15:0] codebase, tempcode_y, tempcode;
    logic  [3:0] src_row;
    logic  [4:0] shdpen;
    logic  [1:0] effect;
    logic [63:0] rowdata;
    logic [15:0] rowfifth;
    logic [LB_AW-1:0] clr_i;
    // Martial can fetch its first descriptor/ROM row while clearing the
    // existing banks. Pixel admission waits one read-after-clear drain edge.
    logic martial_clear, martial_clear_drain;

    wire tile_solid = (drawmode < 4'd4);
    // M5 reference compatibility: jlrh52d300a2 uses ordinary half-weight
    // for marked objects. Preserve fullshadow11f's separate list route.
    // M5 carries its effect selector in fragment_table; 128 marks the
    // foreground class only. The compositor resolves the real K38 command.
    wire [9:0] object_alpha = draw_martial ? 10'd128 : (w6[9:8] == 2'd1) ? alpha1 :
                              (w6[9:8] == 2'd2) ? alpha2 :
                              (w6[9:8] == 2'd3) ? alpha3 : 10'd255;

    // ------------------------------------------------------- geometry (comb)
    // Screen flip is wired through but unexercised: k053246 register 5 reads
    // 0x20 in every captured frame, so both flip bits are clear.
    wire [3:0] szc  = w0[11:8];
    function automatic logic [13:0] half_extent(input logic [23:0] zoom, input logic [1:0] size);
        case (size)
            2'd0: return {3'd0,zoom[23:13]};
            2'd1: return {2'd0,zoom[23:12]};
            2'd2: return {1'b0,zoom[23:11]};
            default: return zoom[23:10];
        endcase
    endfunction

    wire [9:0] wrapmsk = {~opset[6],9'h1ff};

    wire signed [17:0] oxr = $signed({8'd0, w3[9:0]});
    wire signed [17:0] ox1 = (k46r5[0] ? -oxr : oxr) + DXS;
    wire [9:0] ox2 = 10'(ox1 - $signed({2'd0, k46_offx})) & wrapmsk;
    // Y wraps modulo512/1024. Keep ten-bit offset arithmetic separate
    // so the global-flip selector feeds just the final addition.
    wire [9:0] oy_raw = k46r5[1] ? w2[9:0] : (10'd0 - w2[9:0]);
    wire [9:0] oy_offset = 10'(DYS) - k46_offy[9:0];
    wire [9:0] oy2 = (oy_raw + oy_offset) & wrapmsk;
    // registered half-way (D_GEOM), the wrap and the zoom offset follow (D_GEOM2):
    // the whole chain from the K053246 offset registers was a -1.6 ns path
    logic [9:0] ox2_r, oy2_r;
    function automatic logic signed [17:0] unwrap_origin(
        input logic [9:0] value, input logic wrap_512, wrap
    );
        // Subtracting 512 toggles bit 9 with a borrow if that bit was clear.
        // Subtracting 1024 changes only the sign above the ten stored bits.
        return 18'($signed({wrap && !(wrap_512 && value[9]), value[9] ^ (wrap_512 && wrap),value[8:0]}));
    endfunction
    wire wrap_x = opset[6] ? (ox2_r[9] || (&ox2_r[8:6])) : (ox2_r[9] && (|ox2_r[8:7]));
    wire wrap_y = oy2_r[9] || (opset[6] && (&oy2_r[8:7]));
    wire signed [17:0] gox = unwrap_origin(ox2_r,opset[6],wrap_x) - $signed({4'd0,half_extent(zoomx,szc[1:0])});
    wire signed [17:0] goy = unwrap_origin(oy2_r,opset[6],wrap_y) - $signed({4'd0,half_extent(zoomy,szc[3:2])});

    // ------------------------------------------------------ tile row / column
    wire [26:0] yacc_next = yacc + {3'd0, zoomy};
    wire signed [17:0] sy_c = oy + $signed({3'd0, yacc[26:12]});
    wire [12:0] zh_c = nozoom ? 13'd16 : 13'(yacc_next[26:12] - yacc[26:12]);

    wire [26:0] xacc_next = xacc + {3'd0, zoomx};
    wire signed [17:0] sx_c = ox + $signed({3'd0, xacc[26:12]});
    wire [12:0] zw_c = nozoom ? 13'd16 : 13'(xacc_next[26:12] - xacc[26:12]);

    // mirroring, per k053247_draw_yxloop_gx
    wire [3:0] tx2 = {1'b0, tx} << 1;
    wire [3:0] ty2 = {1'b0, ty} << 1;
    wire xmir_alt = (~flipx) ^ (tx2 < width);
    wire ymir_alt = (~flipy) ^ (ty2 >= height);
    wire [2:0] xrev = width[2:0]  - 3'd1 - tx + xa;
    wire [2:0] xfwd = tx + xa;
    wire [2:0] yrev = height[2:0] - 3'd1 - ty + ya;
    wire [2:0] yfwd = ty + ya;
    wire [2:0] xsel = mirrorx ? (xmir_alt ? xrev : xfwd) : (flipx ? xrev : xfwd);
    // the same for the column after this one: its row is asked for as soon as
    // this column's arrives, so the burst runs under this column's pixel loop
    wire [2:0] tx_n = tx + 3'd1;
    wire [3:0] tx2_n = {1'b0, tx_n} << 1;
    wire xmir_alt_n = (~flipx) ^ (tx2_n < width);
    wire [2:0] xrev_n = width[2:0] - 3'd1 - tx_n + xa;
    wire [2:0] xfwd_n = tx_n + xa;
    wire [2:0] xsel_n = mirrorx ? (xmir_alt_n ? xrev_n : xfwd_n) : (flipx ? xrev_n : xfwd_n);
    wire has_next = ({1'b0, tx} + 4'd1) < width;
    logic        pf_valid, pf_have;     // a prefetch is out for the next column; its row has arrived
    logic [63:0] rowdata_pf;
    logic [2:0] empty_flags_pf;
    logic [15:0] rowfifth_pf;
    wire [2:0] ysel = mirrory ? (ymir_alt ? yrev : yfwd) : (flipy ? yrev : yfwd);
    wire fx_c = mirrorx ? xmir_alt : flipx;
    wire fy_c = mirrory ? ymir_alt : flipy;

    // this line's source row, and the clipped destination span for this tile
    // the source row: line - sy, times the row's reciprocal stride, in three
    // registered steps (as one clock the multiply missed the cold corner)
    // Raster line is stable throughout the row. Capture it while the existing
    // line-start clear/list/geometry stages run, before the first D_TYC use.
    // Keep cache/queue line and cancellation on their original cycle.
    logic [8:0] geometry_line;
    always_ff @(posedge clk) geometry_line<=line;
    // synthesis translate_off
    always_ff @(posedge clk)
        if(!reset && !line_start && st==D_R2 && !streaming)
            assert(geometry_line==line)
                else $fatal(1,"Legacy descriptor range requires stable raster line");
    // synthesis translate_on
    wire signed [17:0] lsy = $signed({9'd0, geometry_line}) - sy;
    // At unit scale the physical tile rows are disjoint16-pixel intervals.
    // Select the sole possible row directly; keep all mirroring/code/clip
    // decisions in D_TYC. Other profiles and zoomed objects retain the walk.
    // draw_martial implies draw_family at the same sampled profile edge.
    wire martial_direct_y = draw_martial && stream_enable && nozoom;
    wire maulers_stream = draw_full_sprite_rom && !draw_martial && stream_enable;
    wire signed [17:0] martial_row_delta = $signed({9'd0, geometry_line}) - oy;
    wire signed [17:0] martial_height_pixels = $signed({10'd0,height,4'd0});
    wire martial_row_inside = martial_row_delta>=18'sd0 && martial_row_delta<martial_height_pixels;

    logic  [8:0] lsy_r;
    logic [32:0] ymul_r;
    wire  [3:0] yoff = ymul_r[22:19];

    wire signed [17:0] sxz    = sx + $signed({5'd0, zw}) - 18'sd1;
    wire signed [17:0] pxl_c  = (sx  > CLS) ? sx  : CLS;
    wire signed [17:0] pxr_c  = (sxz < CRS) ? sxz : CRS;
    // Compute both low-nine-bit index candidates before the clip decision.
    (* keep *) wire [8:0] unclipped_last_lbi = 9'(sxz - CLS);
    (* keep *) wire [8:0] viewport_last_lbi = 9'(CRS - CLS);
    wire [8:0] clipped_last_lbi = (sxz < CRS) ? unclipped_last_lbi : viewport_last_lbi;
    // the first drawn pixel's offset into the column, then its source
    // position: a subtract and a multiply, one state each (together they
    // were a -2.2 ns path at 96 MHz)
    logic [9:0] pxoff;
    wire [33:0] xmul = {24'd0, pxoff} * {10'd0, stride_x};

    wire cached_unit_zoom;
    logic [2:0] next_tx;
    // D_TX consumes the prepared index. Retain the current index through
    // row prefetch and pixel stalls independently of the zoom path.
    assign tx = st==D_TX ? next_tx : tx_current;
    logic fast_more_tx;
    function automatic logic span_in_view(input logic signed [17:0] y,
                                          input logic [12:0] h,
                                          input logic signed [17:0] top,bottom);
        logic signed [17:0] last;
        last = y + $signed({5'd0,h}) - 18'sd1;
        return y<=bottom && last>=top;
    endfunction
    wire signed [17:0] martial_direct_sy = $signed({9'd0,geometry_line}) -
                                          $signed({14'd0,martial_row_delta[3:0]});
    // D_TY already registers sy/zh before the sole D_TYC consumer. Test the
    // identical viewport span here, avoiding a second accumulator/zoom chain
    // and object-bound registers. Profile changes reset the active renderer.
    wire row_covers  = (zh != 13'd0) && (lsy >= 18'sd0) &&
                      (lsy < $signed({5'd0, zh})) && span_in_view(sy,zh,CTS,CBS);
    wire col_visible = (zw != 13'd0) && (sx <= CRS) && (sxz >= CLS);
    // The M5 unit-scale shortcut uses the tile index rather than the accumulator.
    // Avoid the generic rounded27-bit accumulator in fast admission/control.
    wire signed [17:0] martial_sx = ox + $signed({11'd0,next_tx,4'd0});
    // draw_martial and CLS/CRS are sampled from the same raw profile edge.
    // Thus the M5 viewport is exactly32..415. Only admitted columns consume
    // the span: sx17..415, right32..430, all positive nine-bit values.
    wire martial_col_visible = martial_sx>=18'sd17 && martial_sx<=18'sd415;
    wire martial_single_pixel = martial_sx==18'sd17 || martial_sx==18'sd415;
    wire [8:0] martial_right = martial_sx[8:0] + 9'd15;
    wire [8:0] martial_last_lbi = martial_sx[8:0]>=9'd400 ? 9'd383 : martial_sx[8:0]-9'd17;
    wire signed [17:0] martial_pxl = martial_sx>18'sd32 ? $signed({9'd0,martial_sx[8:0]}) : 18'sd32;
    wire signed [17:0] martial_pxr = martial_right<9'd415 ? $signed({9'd0,martial_right}) : 18'sd415;
    wire [3:0] martial_pxoff = martial_sx<18'sd32 ? (4'd0-martial_sx[3:0]) : 4'd0;
    wire [LB_AW-1:0] martial_first_lbi = martial_sx<=18'sd32 ? '0 : LB_AW'(martial_sx[8:0]-9'd32);


`ifndef SYNTHESIS
    // Public-consumer invariants behind the storage-width reduction.
    always_ff @(posedge clk) begin
        if (!reset && !line_start && st==D_GEOM2) begin
            assert(gox>=-18'sd32768 && gox<=18'sd32767);
            assert(goy>=-18'sd32768 && goy<=18'sd32767);
        end
        if (!reset && !line_start && st==D_PIX && CLIP_STORE_BITS==9) begin
            assert(pxl>=CLS && pxl<=CRS && pxr>=CLS && pxr<=CRS);
            assert(cur_px>=pxl && cur_px<=pxr);
            assert(next_lbi == LB_AW'(lbi + 1'b1));
            if (INDEXED_PIXELS) assert(indexed_col_end == (lbi >= last_lbi));
        end
    end
`endif

    // ---- pixel extraction from the fetched 16-pixel row ----
    wire [3:0] x_off  = ddax[22:19];
    // Apply X reflection once when the fetched row enters its register.
    // The per-pixel path then needs only the source-column selection; fx
    // no longer crosses pen classification and stream backpressure logic.
    function automatic logic [7:0] reverse_byte(input logic [7:0] value);
        for (int b=0;b<8;b++) reverse_byte[b] = value[7-b];
    endfunction
    function automatic logic [63:0] reflected_row(input logic [63:0] value);
        for (int p=0;p<4;p++) begin
            reflected_row[p*8+:8] = reverse_byte(value[(p+4)*8+:8]);
            reflected_row[(p+4)*8+:8] = reverse_byte(value[p*8+:8]);
        end
    endfunction
    function automatic logic [15:0] reflected_fifth(input logic [15:0] value);
        return {reverse_byte(value[7:0]),reverse_byte(value[15:8])};
    endfunction
    wire [3:0] srccol = x_off;
    // Plane p of pixel c sits at bit planeoffset[p] + xoffset[c], and
    // xoffset jumps from 7 to 32 at pixel 8 -- so the upper half's planes run
    // through bytes 7,6,5,4 while the lower half's run through 3,2,1,0. The
    // byte order reverses across the halves; it does not simply shift.
    wire [7:0] pl0 = srccol[3] ? rowdata[ 7: 0] : rowdata[39:32];   // MSB plane
    wire [7:0] pl1 = srccol[3] ? rowdata[15: 8] : rowdata[47:40];
    wire [7:0] pl2 = srccol[3] ? rowdata[23:16] : rowdata[55:48];
    wire [7:0] pl3 = srccol[3] ? rowdata[31:24] : rowdata[63:56];   // LSB plane
    wire [2:0] plb = 3'd7 - srccol[2:0];
    wire [7:0] pl4 = srccol[3] ? rowfifth[7:0] : rowfifth[15:8];
    wire [4:0] pen = {draw_mystic && pl4[plb], pl0[plb], pl1[plb], pl2[plb], pl3[plb]};
    // Classify all source columns before the ddax-controlled mux. shdpen
    // has exactly three legal values: 1 (full shadow), 15, or 31 (5bpp).
    // The selected pixel then crosses one mux, rather than a mux followed
    // by a general five-bit comparator. No extra pixel cycle is added.
    wire [15:0] plane0={rowdata[7:0],rowdata[39:32]};
    wire [15:0] plane1={rowdata[15:8],rowdata[47:40]};
    wire [15:0] plane2={rowdata[23:16],rowdata[55:48]};
    wire [15:0] plane3={rowdata[31:24],rowdata[63:56]};
    wire [15:0] fifth_plane=draw_mystic ? {rowfifth[7:0],rowfifth[15:8]} : 16'd0;
    wire [15:0] nonzero_columns=plane0|plane1|plane2|plane3|fifth_plane;
    wire [15:0] shadow_columns=shdpen==5'd1 ? nonzero_columns :
        (plane0&plane1&plane2&plane3&(draw_mystic ? fifth_plane : 16'hffff));
    wire pen_nonzero=nonzero_columns[{srccol[3],plb}];
    wire pen_shadow=shadow_columns[{srccol[3],plb}];

    // GX uses 32768 codes; reduce the completed code, including tile offsets.
    function automatic logic [19:0] row_address(input logic [15:0] code, input logic [3:0] row);
        return {(draw_mystic && !draw_full_sprite_rom) ? {1'b0, code[14:0]} : code, row};
    endfunction

    // Track the line-buffer column locally instead of subtracting the
    // visible origin from the signed screen coordinate on every pixel.
    logic [LB_AW-1:0] lbi;
    logic [LB_AW-1:0] next_lbi;
    logic indexed_col_end;
    wire at_col_end = INDEXED_PIXELS ? indexed_col_end : cur_px>=pxr;

    // The Z buffers and the shadow flag are block RAM read a pixel ahead: the
    // word for the pixel being decided was addressed the cycle before -- the
    // row's first pixel while its ROM row is fetched, then each next pixel as
    // the previous one is written. Consecutive pixels of a row have distinct
    // x and rows are several states apart, so a read never meets a write to
    // the same address. (As registers with per-pixel muxes these three were
    // 16K ALUTs, most of the device.)
    wire signed [17:0] lbis_first = pxl - CLS;
    wire solid_candidate = tile_solid && pen_nonzero &&
        !(pen_shadow && (drawmode[0] || (!draw_martial && drawmode[1]))) && ((draw_martial && drawmode[1] ? zb_q[15:8] : zb_q[7:0])>=zcode);
    wire shadow_candidate = !tile_solid && pen_shadow;
    wire streaming = draw_family && stream_enable;
    logic [9:0] legacy_list_idx;
    logic [7:0] legacy_yr_addr;
    logic [10:0] legacy_ram_addr;
    wire [9:0] queued_list_idx;
    wire [7:0] queued_yr_addr;
    wire queued_valid, queued_done;
    wire [31:0] queued_entry;
    wire raw_ready;
    wire [10:0] cached_ram_addr;
    wire [15:0] cached_words[7];
    wire consume_header = st==D_OBJ && order_ready && queued_valid && raw_ready;
    pregx_sprite_word_cache word_cache(
        .clk(clk),.reset(reset || !streaming),.line_start(line_start),
        .head_valid(queued_valid),.head_ent(queued_entry[15:8]),.consume(consume_header),
        .ram_addr(cached_ram_addr),.ram_q(ram_q),.ready(raw_ready),.words(cached_words),.unit_zoom(cached_unit_zoom)
    );
    wire martial_ranges_valid=yr_geometry_key[2] &&
        yr_geometry_key[1:0]=={k46r5[1],opset[6]};
    pregx_sprite_line_queue line_queue(
        .clk(clk),.reset(reset || !streaming),.line_start(line_start),.line(line),
        .list_count(list_count),.list_idx(queued_list_idx),.list_q(list_q),
        // M5 now shares COPY-time Y between list and draw. Reuse bounds
        // only while their live flipY/wrap key matches; otherwise retain
        // the conservative full-range bypass without changing geometry.
        .yr_addr(queued_yr_addr),.yr_q(draw_martial && !martial_ranges_valid ? {11'h400,11'h3ff} : yr_q),.valid(queued_valid),.entry(queued_entry),
        .ready(st==D_OBJ && order_ready && raw_ready),.scan_done(queued_done)
    );
    assign list_idx = streaming ? queued_list_idx : legacy_list_idx;
    assign yr_addr = streaming ? queued_yr_addr : legacy_yr_addr;
    assign ram_addr = streaming ? cached_ram_addr : legacy_ram_addr;
    assign order_valid=streaming && st==D_OBJ && queued_valid && raw_ready;
    assign order_priority=queued_entry[31:24];
    assign order_deferred=queued_entry[3:2]==2'd1 || queued_entry[3:2]==2'd2;
    assign fragment_valid=streaming && !martial_clear && st==D_PIX && (solid_candidate || shadow_candidate);
    assign fragment_x=lbi;
    assign fragment_pen=draw_mystic ? {color[6:0],pen} : {color,pen[3:0]};
    assign fragment_level=drawmode[1] ? object_level : 10'd255;
    assign fragment_shadow=!tile_solid;
    assign fragment_table=(draw_martial && tile_solid) ? effect : shtab;
    assign fragment_condition=shadow_condition;
    assign fragment_z=zcode;
    assign fragment_pri=opri;
    // Keep pixel-data classification out of the stream-ready feedback.
    wire advance_pixel=(!streaming || fragment_ready) && !martial_clear;
    // The final direct-mode pixel has a fully registered geometry predicate.
    // Keep it before the late consumer-ready decision, rather than routing
    // that decision through the column/mode/next-object selection chain.
    wire advance_column_early = martial_direct_y || maulers_stream;
    (* keep *) wire last_sprite_column=advance_column_early && !fast_more_tx;
    // The collapsed M5unitzoom column stage primes the first Z read on
    // its own edge; the following PIX/ROWW sees the same registered word.
    wire [LB_AW-1:0] rd_lbi = (martial_direct_y && st==D_TX) ? martial_first_lbi :
        (st==D_PIX) ? (advance_pixel ? next_lbi : lbi) : lbis_first[LB_AW-1:0];
    logic [15:0] zb_q;
    logic [15:0] szb_q;
    logic [10:0] sh_q;
    always_ff @(posedge clk) begin
        zb_q  <= zbuf[rd_lbi];
        szb_q <= szbuf[rd_lbi];
        sh_q  <= shade[bank][rd_lbi];
    end
    wire [7:0] szb_z = szb_q[15:8];
    wire [7:0] szb_p = szb_q[7:0];
    // the decided pixel, one cycle ahead of its write
    logic            px_valid_a, solid_a, shade_a, ovl_a;
    logic z_alpha_a;
    logic [7:0] z_other_a;
    logic [LB_AW-1:0] lbi_a;
    logic      [4:0] pen_a;
    wire [11:0] palette_a = draw_mystic ? {color[6:0], pen_a} : {color, pen_a[3:0]};

    /* verilator lint_on UNUSEDSIGNAL */

    // Immutable raw sprite rows only; descriptor, flip, colour and priority
    // stay outside the cache. Other profiles retain their original port path.
    logic row_rom_req;
    logic [19:0] row_rom_addr;
    (* preserve *) logic [3:0] row_rom_set;
    (* preserve *) logic [4:0] row_rom_wide_set;
    wire [19:0] direct_row = row_address(tempcode_y + {10'd0, xoffset(xsel)}, src_row);
    wire [19:0] next_row = row_address(tempcode_y + {10'd0, xoffset(xsel_n)}, src_row);
    wire [19:0] held_row = row_address(tempcode, src_row);

    // Every address launch captures the tag lookup index on the same edge.
    // Prefetch and abort still update the original request independently.
    task automatic latch_row(input logic [19:0] address);
        row_rom_addr <= address;
        row_rom_set <= pregx_sprite_row_set(address);
        row_rom_wide_set <= pregx_sprite_wide_set(address);
    endtask

    wire row_rom_ack;
    wire [63:0] row_rom_q;
    wire [15:0] row_rom_fifth;
    wire vio_row_cache = draw_row_family && stream_enable;
    wire row_pipeline = draw_row_family && stream_enable;
    wire cache_row_ack;
    wire [63:0] cache_row_q;
    wire [15:0] cache_row_fifth;
    logic vio_row_ack;
    logic [63:0] vio_row_q;
    logic [15:0] piped_row_fifth;
    logic [2:0] vio_empty_flags;
    pregx_vio_sprite_cache #(.PREHASHED(1'b1)) row_cache(
        .clk(clk),.reset(reset),.enable(vio_row_cache),.fast_response(draw_full_sprite_rom),
        .wide_cache(draw_full_sprite_rom && !draw_martial),
        .c_req(row_rom_req && (!row_pipeline || !vio_row_ack)),
        .c_addr(row_rom_addr),.c_set(row_rom_set),.c_wide_set(row_rom_wide_set),
        .c_ack(cache_row_ack),.c_q(cache_row_q),.c_fifth(cache_row_fifth),
        .m_req(rom_req),.m_addr(rom_addr),.m_ack(rom_ack),.m_q(rom_q),.m_fifth(rom_fifth)
    );
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!reset && row_rom_req) begin
            assert (row_rom_set == pregx_sprite_row_set(row_rom_addr));
            assert (row_rom_wide_set == pregx_sprite_wide_set(row_rom_addr));
        end
    // synthesis translate_on

    // Cut the cache cancellation compare/ACK path before the drawer FSM.
    // The drawer holds its request/address until it consumes this response;
    // suppress reacceptance during that delayed ACK. A new line abandons both
    // the old request and pending response before any next-line consumption.
    // Other profiles retain the original combinational request/ACK/data path.
    always_ff @(posedge clk) begin
        // Payload is meaningful only with ACK; avoid putting the cache's
        // cancellation compare on all64 payload register enables.
        vio_row_q <= cache_row_q;
        piped_row_fifth <= cache_row_fifth;
        // Classify the same raw word at the existing response boundary.
        // These three predicates are independent of mode, colour and flip.
        vio_empty_flags <= row_empty_flags(cache_row_q,cache_row_fifth,draw_full_sprite_rom);
        if (reset || !row_pipeline || line_start) vio_row_ack <= 1'b0;
        else vio_row_ack <= cache_row_ack;
    end
    // cache.enable equals row_pipeline. Its disabled output is the raw ROM
    // port, so use that exact bypass without a cancelled compare/ACK cone.
    assign row_rom_ack = row_pipeline ? vio_row_ack : rom_ack;
    assign row_rom_q = row_pipeline ? vio_row_q : rom_q;
    assign row_rom_fifth = row_pipeline ? piped_row_fifth : rom_fifth;

    // Whole-row conservative rejection, before Z/clip/zoom: these operations
    // cannot create a pen missing from the raw row. Mode2 deliberately keeps
    // the existing candidate semantics; this is not an alpha/shadow correction.
    function automatic logic empty_vio_row(input logic [63:0] raw,
                                            input logic [3:0] mode);
        logic [15:0] p0,p1,p2,p3,u,a;
        p0={raw[39:32],raw[7:0]};p1={raw[47:40],raw[15:8]};
        p2={raw[55:48],raw[23:16]};p3={raw[63:56],raw[31:24]};
        u=p0|p1|p2|p3;a=p0&p1&p2&p3;
        case(mode)
            4'd0,4'd2,4'd5:return u==16'd0;
            4'd1,4'd3:return (u & ~a)==16'd0;
            4'd4:return a==16'd0;
            default:return 1'b0;
        endcase
    endfunction

    function automatic logic [2:0] row_empty_flags(input logic [63:0] raw,
                                                  input logic [15:0] fifth,
                                                  input logic five_planes);
        logic [15:0] p0,p1,p2,p3,u,a;
        p0={raw[39:32],raw[7:0]};p1={raw[47:40],raw[15:8]};
        p2={raw[55:48],raw[23:16]};p3={raw[63:56],raw[31:24]};
        u=p0|p1|p2|p3|(five_planes ? fifth : 16'd0);
        a=p0&p1&p2&p3&(five_planes ? fifth : 16'hffff);
        return {a==16'd0,(u & ~a)==16'd0,u==16'd0};
    endfunction
    function automatic logic empty_from_flags(input logic [2:0] flags,
                                                input logic [3:0] mode);
        case(mode)
            4'd0,4'd2,4'd5:return flags[0];
            4'd1,4'd3:return flags[1];
            4'd4:return flags[2];
            default:return 1'b0;
        endcase
    endfunction

    // -------------------------------------------------------------------- FSM
    always_ff @(posedge clk) begin
        px_valid_a <= 1'b0;
        if (reset) begin
            st <= D_IDLE; busy <= 1'b0; bank <= 1'b0;
            martial_clear<=1'b0;martial_clear_drain<=1'b0;
            row_rom_req <= 1'b0; shadow_overlap <= 1'b0; pf_valid <= 1'b0; pf_have <= 1'b0;
            dbg_objs <= '0; dbg_rows <= '0; dbg_cols <= '0; dbg_pxw <= '0;
        end else if (line_start && st != D_IDLE) begin
            // the previous line overran its budget: abandon it and start this
            // one, as the hardware would -- whatever was drawn is what shows
            bank <= ~bank; busy <= 1'b1;
            row_rom_req <= 1'b0; pf_valid <= 1'b0; pf_have <= 1'b0; clr_i <= '0; st <= (draw_martial && streaming) ? D_OBJ : D_CLR;
            martial_clear<=draw_martial && streaming;martial_clear_drain<=1'b0;
            if(draw_martial && streaming)obj_i<='0;
        end else begin
            // An invisible column has no stride consumer. Prepare the unit
            // stride without waiting for the geometry clip.
            if ((st==D_TX && martial_direct_y) ||
                (st==D_TXC && draw_row_family && stream_enable && nozoom))
                stride_x <= 24'h080000;
            else if(st==D_SX2) stride_x <= recip_q;
            if(martial_clear) begin
                if(martial_clear_drain)begin martial_clear<=1'b0;martial_clear_drain<=1'b0;end
                else if(clr_i==last_visible)martial_clear_drain<=1'b1;
                else clr_i<=clr_i+1'b1;
            end
            // a prefetched row arriving while the pixel loop runs
            if (pf_valid && !pf_have && row_rom_ack && st != D_ROWW) begin
                rowdata_pf <= row_rom_q; rowfifth_pf <= row_rom_fifth;
                empty_flags_pf <= vio_empty_flags;
                row_rom_req <= 1'b0; pf_have <= 1'b1;
            end
            case (st)
                D_IDLE: begin
                    busy <= 1'b0;
                    if (line_start) begin
                        bank <= ~bank; busy <= 1'b1; clr_i <= '0; st <= (draw_martial && streaming) ? D_OBJ : D_CLR;
            martial_clear<=draw_martial && streaming;martial_clear_drain<=1'b0;
            if(draw_martial && streaming)obj_i<='0;
                    end
                end

                D_CLR: begin
                    // clear the bank we are about to render into, not the one
                    // being scanned out (the writes are in the chain below)
                    if (clr_i == last_visible) begin
                        obj_i <= '0;
                        if (!streaming && list_count == 10'd0) begin st <= D_IDLE; busy <= 1'b0; end
                        else st <= D_OBJ;
                    end else clr_i <= clr_i + 1'd1;
                end

                D_OBJ: begin
                    if (streaming) begin
                        // Only Y-visible headers enter the RGB ordering path.
                        // Prefetch runs during clear and the current object's
                        // pixel work; preserve every bit and original order.
                        if (consume_header) begin
                            ent <= queued_entry[15:8];
                            zcode <= queued_entry[23:16];
                            opri <= queued_entry[31:24];
                            drawmode <= queued_entry[7:4];
                            shtab <= queued_entry[1:0];
                            shadow_condition <= queued_entry[3:2];
                            shdpen <= (queued_entry[7:4] == 4'd5) ? 5'd1 : (draw_mystic ? 5'd31 : 5'd15);
                            w0<=cached_words[0];w1<=cached_words[1];w2<=cached_words[2];
                            w3<=cached_words[3];w4<=cached_words[4];w5<=cached_words[5];
                            w6<=cached_words[6];
                            dbg_objs <= dbg_objs + 1'd1;
                            if(draw_full_sprite_rom && cached_unit_zoom) begin
                                scalex<=10'h40;scaley<=10'h40;
                                zoomx<=24'h010000;zoomy<=24'h010000;
                                st<=D_GEOM;
                            end else st <= D_ZY_FAST;
                        end else if (queued_done && !queued_valid) begin
                            st <= D_IDLE; busy <= 1'b0;
                        end
                    end else begin
                        legacy_list_idx <= obj_i; dbg_objs <= dbg_objs + 1'd1; st <= D_OBJW;
                    end
                end
                D_OBJW: st <= D_R0;

                D_R0: if(!streaming || order_ready) begin
                    ent      <= list_q[15:8];
                    legacy_yr_addr <= list_q[15:8];
                    zcode    <= list_q[23:16];
                    opri     <= list_q[31:24];
                    drawmode <= list_q[7:4];
                    shtab    <= list_q[1:0];
                    shadow_condition<=list_q[3:2];
                    shdpen   <= (list_q[7:4] == 4'd5) ? 5'd1 : (draw_mystic ? 5'd31 : 5'd15);
                    legacy_ram_addr <= {list_q[15:8], 3'd0};
                    st <= D_R1;
                end
                // The address register and the RAM read are both registered, so
                // ram_q lags the address by two states: word 0 arrives in D_R2.
                D_R1:  begin legacy_ram_addr <= {ent, 3'd1};                st <= D_R2;  end
                // the builder's line range for this entry (asked for in D_R0) is
                // here now: an object that misses the line costs five clocks
                D_R2:  begin
                    legacy_ram_addr <= {ent, 3'd2}; w0 <= ram_q;
                    if (!streaming &&
                        ($signed({9'd0, geometry_line}) < $signed({{7{yr_q[21]}}, yr_q[21:11]}) ||
                         $signed({9'd0, geometry_line}) > $signed({{7{yr_q[10]}}, yr_q[10:0]}))) st <= D_NEXTOBJ;
                    else st <= D_R3;
                end
                D_R3:  begin legacy_ram_addr <= {ent, 3'd3}; w1 <= ram_q;   st <= D_R4;  end
                D_R4:  begin legacy_ram_addr <= {ent, 3'd4}; w2 <= ram_q;   st <= D_R5;  end
                D_R5:  begin legacy_ram_addr <= {ent, 3'd5}; w3 <= ram_q;   st <= D_R6;  end
                D_R6:  begin legacy_ram_addr <= {ent, 3'd6}; w4 <= ram_q;   st <= D_LAT; end
                D_LAT: begin w5 <= ram_q;                            st <= D_ZY;  end

                D_ZY: begin
                    w6 <= ram_q;
                    scaley <= w4[9:0]; zoom_addr <= w4[9:0];
                    st <= D_ZYW;
                end
                D_ZY_FAST: begin
                    // Streaming raw words were prefetched from the immutable
                    // visible-frame SRAM snapshot while the previous object ran.
                    scaley <= w4[9:0]; zoom_addr <= w4[9:0]; st <= D_ZYW;
                end
                D_ZYW: st <= D_ZY2;
                D_ZY2: begin
                    zoomy     <= zoom_q;
                    scalex    <= w0[14] ? scaley : w5[9:0];
                    zoom_addr <= w0[14] ? scaley : w5[9:0];
                    st <= D_ZXW;
                end
                D_ZXW: st <= D_ZX2;
                D_ZX2: begin zoomx <= zoom_q; st <= D_GEOM; end

                D_GEOM: begin
                    object_level<=object_alpha;
                    // Keep raw mode2/3 in the ordered list; alpha gating is
                    // a draw operation, before writing any object Z/pixel.
                    if (draw_family && drawmode[1] && object_alpha == 10'd255)
                        drawmode <= drawmode & 4'hd;
                    nozoom  <= (scalex == 10'h40) && (scaley == 10'h40);
                    mirrorx <= w6[14];
                    mirrory <= w6[15];
                    flipx   <= w6[14] ? 1'b0    : (w0[12] ^ k46r5[0]);
                    flipy   <= w6[15] ? w0[13]  : (w0[13] ^ k46r5[1]);
                    // gaiapols_sprite_callback
                    color   <= colorbase | {2'd0, !draw_family && w6[9], 5'd0} | {3'd0, w6[4:0]};
                    effect  <= draw_family ? w6[9:8] : 2'b00;
                    width   <= 4'd1 << szc[1:0];
                    height  <= 4'd1 << szc[3:2];
                    xa <= {2'd0, w1[0]} + {1'd0, w1[2], 1'b0} + {w1[4], 2'd0};
                    ya <= {2'd0, w1[1]} + {1'd0, w1[3], 1'b0} + {w1[5], 2'd0};
                    codebase <= w1 & ~16'h003f;
                    ox2_r <= ox2;
                    oy2_r <= oy2;
                    st <= (draw_family && drawmode[1] && object_alpha == 10'd0) ? D_NEXTOBJ : D_GEOM2;
                end
                D_GEOM2: begin
                    ox_store <= 16'(gox);
                    oy_store <= 16'(goy);
                    ty <= 3'd0; yacc <= 27'd2048;
                    st <= D_TY;
                end

                // ---- find the tile row covering this line ----
                D_TY: begin
                    if(martial_direct_y) begin
                        if(martial_row_inside) begin
                            ty<=martial_row_delta[6:4];
                            sy<=martial_direct_sy;
                            zh<=13'd16;st<=D_TYC;
                        end else st<=D_NEXTOBJ;
                    end else begin
                        sy<=sy_c;zh<=zh_c;
                        st<=D_TYC;
                    end
                end
                D_TYC: begin
                    if (row_covers) begin
                        dbg_rows <= dbg_rows + 1'd1;
                        recip_addr <= zh[10:0];
                        fy         <= fy_c;
                        tempcode_y <= codebase + {10'd0, yoffset(ysel)};
                        if(martial_direct_y || (maulers_stream && nozoom)) begin
                            // recip[16]=0x080000, so the original multiply
                            // selects exactly lsy[3:0], with the same fy_c.
                            src_row<=fy_c ? ~lsy[3:0] : lsy[3:0];
                            next_tx<=3'd0;xacc<=27'd2048;st<=D_TX;
                        end else st <= D_SY1;
                    end else if(martial_direct_y) begin
                        // No other physical row can cover this same line.
                        st<=D_NEXTOBJ;
                    end else if (ty == height[2:0] - 3'd1) begin
                        st <= D_NEXTOBJ;
                    end else begin
                        ty <= ty + 3'd1; yacc <= yacc_next; st <= D_TY;
                    end
                end
                D_SY1: begin lsy_r <= lsy[8:0]; st <= D_SY2; end
                D_SY2: begin stride_y <= recip_q; st <= D_SY3; end
                D_SY3: begin ymul_r <= {24'd0, lsy_r} * {9'd0, stride_y}; st <= D_SY4; end
                D_SY4: begin
                    src_row <= fy ? (~yoff) : yoff;
                    next_tx <= 3'd0; xacc <= 27'd2048;
                    st <= D_TX;
                end

                // ---- walk the tiles across that row ----
                D_TX: begin
                    sx<=sx_c;zw<=zw_c;
                    fast_more_tx<=has_next;
                    tx_current<=next_tx;
                    next_tx<=next_tx+3'd1;
                    // xacc is consumed only by the next D_TX in direct mode.
                    // Advance before painting; no late fragment-ready carry.
                    if(advance_column_early && has_next) xacc<=xacc_next;
                    if(martial_direct_y) begin
                        if(martial_col_visible) begin
                            dbg_cols<=dbg_cols+1'd1;recip_addr<=11'd16;
                            fx<=fx_c;tempcode<=tempcode_y+{10'd0,xoffset(xsel)};
                            pxl_store <= CLIP_STORE_BITS'(martial_pxl);
                            if (INDEXED_PIXELS) begin
                                last_lbi <= martial_last_lbi;
                                indexed_col_end <= martial_single_pixel;
                            end else pxr_fallback<=martial_pxr;
                            pxoff<={6'd0,martial_pxoff};
                            ddax<={9'd0,martial_pxoff,19'd0};
                            if(!INDEXED_PIXELS) cur_px_fallback<=martial_pxl;lbi<=martial_first_lbi;
                            next_lbi <= martial_first_lbi + 1'b1;
                            if(pf_valid && pf_have)begin
                                rowdata<=fx_c ? reflected_row(rowdata_pf) : rowdata_pf;
                                rowfifth<=fx_c ? reflected_fifth(rowfifth_pf) : rowfifth_pf;
                                pf_have<=1'b0;
                                if(has_next)begin latch_row(next_row);row_rom_req<=1'b1;end
                                else pf_valid<=1'b0;
                                if(empty_from_flags(empty_flags_pf,drawmode))begin
                                    if(tx==width[2:0]-3'd1)st<=D_NEXTOBJ;
                                    else st<=D_TX;
                                end else st<=D_PIX;
                            end else if(pf_valid)st<=D_ROWW;
                            else begin
                                latch_row(direct_row);
                                row_rom_req<=1'b1;st<=D_ROWW;
                            end
                        end else begin
                            if(pf_valid)begin row_rom_req<=1'b0;pf_valid<=1'b0;pf_have<=1'b0;end
                            if(tx==width[2:0]-3'd1)st<=D_NEXTOBJ;
                            else st<=D_TX;
                        end
                    end else st<=D_TXC;
                end
                D_TXC: begin
                    if (col_visible) begin
                        dbg_cols <= dbg_cols + 1'd1;
                        recip_addr <= zw[10:0];
                        fx         <= fx_c;
                        tempcode   <= tempcode_y + {10'd0, xoffset(xsel)};
                        // The current column's row address is already known.
                        // Start a cold fetch while the clipped X span is prepared.
                        if (maulers_stream && !pf_valid) begin
                            latch_row(direct_row);
                            row_rom_req <= 1'b1;
                            pf_valid <= 1'b1;
                            pf_have <= 1'b0;
                        end
                        if (draw_row_family && stream_enable && nozoom) begin
                            // Nozoom fixes zw=16 and recip[16]=0x080000.
                            // Capture the same clipped span/offset directly;
                            // D_SX3 still performs the normal Z prime, ROM/
                            // prefetch admission and registered pixel start.
                            pxl_store <= CLIP_STORE_BITS'(pxl_c);
                            if (INDEXED_PIXELS) begin
                                last_lbi <= clipped_last_lbi;
                            end else pxr_fallback<=pxr_c;
                            pxoff <= 10'(pxl_c - sx);
                            st <= D_SX3;
                        end else st <= D_SX1;
                    end else begin
                        if (pf_valid) begin row_rom_req <= 1'b0; pf_valid <= 1'b0; pf_have <= 1'b0; end   // not wanted after all
                        if (maulers_stream) st <= fast_more_tx ? D_TX : D_NEXTOBJ;
                        else st <= D_NEXTTX;
                    end
                end
                D_SX1: st <= D_SX2;
                D_SX2: begin
                    pxl_store <= CLIP_STORE_BITS'(pxl_c);
                    if (INDEXED_PIXELS) begin
                        last_lbi <= clipped_last_lbi;
                    end else pxr_fallback<=pxr_c;
                    st <= D_SX2B;
                end
                D_SX2B: begin
                    pxoff <= 10'(pxl - sx);      // at most a tile column's width
                    st <= D_SX3;
                end
                D_SX3: begin
                    ddax     <= xmul[31:0];
                    if(!INDEXED_PIXELS) cur_px_fallback<=pxl;
                    lbi      <= lbis_first[LB_AW-1:0];
                    next_lbi <= LB_AW'(lbis_first) + 1'b1;
                    indexed_col_end <= LB_AW'(lbis_first) >= LB_AW'(last_lbi);
                    if (pf_valid && pf_have) begin              // this column's row came early
                        rowdata <= fx ? reflected_row(rowdata_pf) : rowdata_pf;
                        rowfifth <= fx ? reflected_fifth(rowfifth_pf) : rowfifth_pf; pf_have <= 1'b0;
                        if (has_next) begin latch_row(next_row); row_rom_req <= 1'b1; end
                        else pf_valid <= 1'b0;
                        if(draw_row_family && stream_enable && empty_from_flags(empty_flags_pf,drawmode)) begin
                            if(advance_column_early) begin
                                if(!fast_more_tx)st<=D_NEXTOBJ;
                                else st<=D_TX;
                            end else st<=D_NEXTTX;
                        end else st<=D_PIX;
                    end else if (pf_valid) begin                // still on its way
                        st <= D_ROWW;
                    end else begin
                        latch_row(held_row);
                        row_rom_req  <= 1'b1;
                        st <= D_ROWW;
                    end
                end
                // (a prefetched row can land on the clock the wait begins: then it
                // is already in rowdata_pf)
                D_ROWW: if (row_rom_ack || (pf_valid && pf_have)) begin
                    rowdata <= fx ? reflected_row((pf_valid && pf_have) ? rowdata_pf : row_rom_q)
                                  : ((pf_valid && pf_have) ? rowdata_pf : row_rom_q);
                    rowfifth <= fx ? reflected_fifth((pf_valid && pf_have) ? rowfifth_pf : row_rom_fifth)
                                   : ((pf_valid && pf_have) ? rowfifth_pf : row_rom_fifth);
                    if (has_next) begin                         // ask for the next column's row now
                        latch_row(next_row); row_rom_req <= 1'b1;
                        pf_valid <= 1'b1; pf_have <= 1'b0;
                    end else begin row_rom_req <= 1'b0; pf_valid <= 1'b0; end
                    if(draw_row_family && stream_enable && empty_from_flags(
                        (pf_valid && pf_have) ? empty_flags_pf : vio_empty_flags,drawmode)) begin
                        if(advance_column_early) begin
                            if(!fast_more_tx)st<=D_NEXTOBJ;
                            else st<=D_TX;
                        end else st<=D_NEXTTX;
                    end else st<=D_PIX;
                end

                // The pixel loop is two stages: this state decides pixel n
                // (its pen, the Z and shadow compares) into registers while
                // the block below writes pixel n-1 -- the decision straight
                // into the line-buffer write enables was the design's tightest
                // path. A row's last write lands in the D_NEXTTX cycle.
                D_PIX: if(advance_pixel) begin
                    px_valid_a <= 1'b1;
                    z_alpha_a<=draw_martial && drawmode[1];
                    z_other_a<=draw_martial && drawmode[1] ? zb_q[7:0] : zb_q[15:8];
                    lbi_a <= lbi; pen_a <= pen; ovl_a <= sh_q[10];
                    // drawmode 1 also rejects the shadow pen
                    solid_a <= solid_candidate;
                    shade_a <= !tile_solid && pen_shadow && (szb_z >= zcode) && (szb_p > opri);
                    ddax <= ddax + {8'd0, stride_x};
                    lbi <= next_lbi;
                    next_lbi <= next_lbi + 1'b1;
                    indexed_col_end <= (next_lbi == LB_AW'(last_lbi));
                    if (at_col_end) begin
                        if(last_sprite_column) st<=D_NEXTOBJ;
                        else if(advance_column_early) st<=D_TX;
                        else st<=D_NEXTTX;
                    end
                    else if(!INDEXED_PIXELS) cur_px_fallback<=cur_px + 18'sd1;
                end

                D_NEXTTX: begin
                    if (tx == width[2:0] - 3'd1) st <= D_NEXTOBJ;
                    else begin xacc <= xacc_next; st <= D_TX; end
                end

                D_NEXTOBJ: begin
                    if (streaming) begin obj_i <= obj_i + 10'd1; st <= D_OBJ; end
                    else if (obj_i + 10'd1 == list_count) begin st <= D_IDLE; busy <= 1'b0; end
                    else begin obj_i <= obj_i + 10'd1; st <= D_OBJ; end
                end

                default: st <= D_IDLE;
            endcase

            // ---- one write per buffer per cycle: the pixel decided last
            // cycle, else the line clear. One statement chain per RAM, so
            // Quartus sees one write port (two, and every buffer became
            // registers: 25K ALUTs)
            if (px_valid_a && solid_a) begin
                dbg_pxw <= dbg_pxw + 1'd1;
                zbuf[lbi_a] <= z_alpha_a ? {zcode,z_other_a} : {z_other_a,zcode};
                // Solid objects from the actual builder have pri=w6&E0.
                // Shadow/szbuf keep their full 8-bit priority, including shdpri.
                solid[bank][lbi_a]  <= {1'b1, palette_a, opri[7:5], effect};
                shade[bank][lbi_a]  <= 11'd0;  // a later solid clears the shadow
            end else if (px_valid_a && shade_a) begin
                szbuf[lbi_a]        <= {zcode, opri};
                shade[bank][lbi_a]  <= {1'b1, shtab, opri};
                if (ovl_a) shadow_overlap <= 1'b1;
            end else if (st == D_CLR || (martial_clear && !martial_clear_drain)) begin
                solid[bank][clr_i] <= '0;
                shade[bank][clr_i] <= '0;
                zbuf[clr_i]  <= 16'hffff;
                szbuf[clr_i] <= 16'hffff;
            end
        end
    end
endmodule

// Pocket adaptation of the read-only row-cache request/ACK contract compared
// with decoryah Arcade-ViolentStorm_MiSTer @5865269bc1b149645489a9ad141b4d95097c7530,
// rtl/spr_rowcache.sv (GPL-3.0, original provenance in docs/M3_VIO03_CACHE.md).
// Store each raw 80-bit row in two 40-bit words of one M10K.
// Maulers uses all 256 words, through 64 two-way sets. The other
// profiles keep their original 16-set mapping and replacement order.
`default_nettype none
module pregx_vio_sprite_cache #(parameter bit PREHASHED = 1'b0) (
    input wire clk,reset,enable,fast_response,wide_cache,
    input wire c_req,input wire [19:0] c_addr,input wire [3:0] c_set,input wire [4:0] c_wide_set,
    output wire c_ack,output wire [63:0] c_q,output wire [15:0] c_fifth,
    output wire m_req,output wire [19:0] m_addr,
    input wire m_ack,input wire [63:0] m_q,input wire [15:0] m_fifth
);
    typedef enum logic [2:0] {C_IDLE,C_LOOK,C_READ0,C_READ1,C_RESP,C_MISS,C_FILLHI,C_PRIME} cache_state_t;
    cache_state_t state;
    logic [6:0] replace_slot,read_slot;
    logic [19:0] address_r;
    wire [3:0] folded_set = PREHASHED ? c_set : pregx_sprite_row_set(c_addr);
    wire [4:0] wide_set = PREHASHED ? c_wide_set : pregx_sprite_wide_set(c_addr);
    wire [4:0] lookup_set = wide_cache ? wide_set : {1'b0,folded_set};
    logic [4:0] lookup_set_r;
    logic [1:0] fill_way_r;
    wire [3:0] hit;
    wire [3:0] tag_valid_r;
    wire hit_any = |hit;
    wire [1:0] hit_way = {hit[2] || hit[3], hit[1] || hit[3]};
    wire [1:0] fill_way;
    wire write_victim=enable && !reset && state==C_FILLHI;
    wire [1:0] next_victim=wide_cache ? replace_slot[6:5]+2'd1 : {1'b0,~replace_slot[5]};
    pregx_sprite_tag_mlab #(.WIDTH(2)) victim_table (
        .clk(clk), .we(write_victim), .write_addr(replace_slot[4:0]),
        .write_tag(next_victim), .read_addr(lookup_set), .read_tag(fill_way)
    );
    // Reset clears valid tags. Until the set fills, take its first vacant
    // way. The pointer has been written before a full set can consult it.
    wire [1:0] replace_way=!tag_valid_r[0] ? 2'd0 : !tag_valid_r[1] ? 2'd1 :
        (wide_cache && !tag_valid_r[2]) ? 2'd2 : (wide_cache && !tag_valid_r[3]) ? 2'd3 : fill_way_r;
    genvar way;
    generate
    for (way=0; way<4; way=way+1) begin: tag_bank
        wire [15:0] tag;
        logic [15:0] tag_r;
        logic valid_r;
        logic [31:0] valid;
        assign tag_valid_r[way]=valid_r;
        assign hit[way]=valid_r && tag_r==address_r[19:4];
        wire fill_tag = enable && !reset && state==C_FILLHI && replace_slot[6:5]==2'(way);
        pregx_sprite_tag_mlab tags (
            .clk(clk), .we(fill_tag), .write_addr(replace_slot[4:0]),
            .write_tag(address_r[19:4]), .read_addr(lookup_set), .read_tag(tag)
        );
        always_ff @(posedge clk) begin
            // IDLE samples the MLAB before LOOK compares registered tags.
            tag_r<=tag;
            valid_r<=(way<2 || wide_cache) && valid[lookup_set];
            if (reset || !enable) valid<='0;
            else if (fill_tag) valid[replace_slot[4:0]]<=1'b1;
        end
    end
    endgenerate
    (* ramstyle="M10K" *) logic [39:0] data_mem[256];
    logic [39:0] data_q,low_r,high_r,fill_high;
    wire same_request=c_req && c_addr==address_r;
    wire fill_low=enable && !reset && state==C_MISS && same_request && m_ack;
    // Keep ownership/cancellation before the late reset/profile permission.
    // Payload selection depends only on the disjoint MISS/FILLHI states;
    // identical write enables retain residency and cancellation behavior.
    (* keep *) wire fill_write_raw=(state==C_MISS && same_request && m_ack) || state==C_FILLHI;
    wire fill_write=enable && !reset && fill_write_raw;
    wire fill_high_phase=state==C_FILLHI;
    wire read_low_at_lookup=fast_response && state==C_LOOK;
    wire [7:0] read_address=read_low_at_lookup ?
        {hit_way,lookup_set_r,1'b0} : {read_slot,state==C_READ0};

    // Full-size profiles issue the low-word read in the lookup cycle.
    // Other profiles retain the separate prime and response stages.
    // synthesis translate_off
    always_ff @(posedge clk)
        if(!reset && enable && state==C_LOOK && same_request && !$onehot0(hit))
            $fatal(1,"Sprite cache duplicate valid row tags");
    // synthesis translate_on
    always_ff @(posedge clk) begin
        data_q<=data_mem[read_address];
        if(fill_write)
            data_mem[{replace_slot,fill_high_phase}]<=fill_high_phase ?
                fill_high : {m_fifth[7:0],m_q[31:0]};
    end
    always_ff @(posedge clk) begin
        if(reset || !enable) begin
            state<=C_IDLE;read_slot<='0;
            address_r<='0;
        end else case(state)
            C_IDLE:if(c_req) begin
                address_r<=c_addr;
                lookup_set_r<=lookup_set;
                fill_way_r<=fill_way;
                state<=C_LOOK;
            end
            C_LOOK:if(!same_request) state<=C_IDLE;
                else if(hit_any)begin
                    read_slot<={hit_way,lookup_set_r};state<=fast_response ? C_READ0 : C_PRIME;
                end else begin
                    replace_slot<={replace_way,lookup_set_r};
                    state<=C_MISS;
                end
            C_PRIME:if(!same_request)state<=C_IDLE;else state<=C_READ0;
            C_READ0:if(!same_request) state<=C_IDLE;
                else begin low_r<=data_q;state<=C_READ1;end
            C_READ1:if(!same_request) state<=C_IDLE;
                else if (fast_response) state<=C_IDLE;
                else begin high_r<=data_q;state<=C_RESP;end
            C_RESP:state<=C_IDLE;
            C_MISS:if(!same_request) state<=C_IDLE;
                else if(m_ack) begin fill_high<={m_fifth[15:8],m_q[63:32]};state<=C_FILLHI;end
            C_FILLHI:state<=C_IDLE;
            default:state<=C_IDLE;
        endcase
    end
    // Requests can be withdrawn or change on an abort; no stale response is
    // admitted. A completed miss may finish its immutable fill after c_req
    // changes. Full machine/profile/ROM reset invalidates every cache entry.
    // The bus sees only the latched address of an admitted miss. The
    // exact current-address match remains at the acknowledgement consumer.
    (* keep *) wire miss_request = state==C_MISS && c_req;
    assign m_req=enable ? (!reset && miss_request) : c_req;
    assign m_addr=enable ? address_r : c_addr;
    // During READ1 the payload RAM has already delivered the high word.
    // Full-size profiles consume it with the saved low word on the READ1 edge.
    wire early_hit = fast_response && state==C_READ1;
    wire cache_response = state==C_RESP || early_hit;
    wire [39:0] response_high = early_hit ? data_q : high_r;
    assign c_ack=enable ? (!reset && same_request && (cache_response || fill_low)) : m_ack;
    assign c_q=enable && cache_response ? {response_high[31:0],low_r[31:0]} : m_q;
    assign c_fifth=enable && cache_response ? {response_high[39:32],low_r[39:32]} : m_fifth;
endmodule

// Synchronous fill and an asynchronous lookup. C_FILLHI never consumes
// a lookup, so the value during a same-address write is immaterial.
module pregx_sprite_tag_mlab #(parameter int WIDTH=16) (
    input wire clk, we,
    input wire [4:0] write_addr, read_addr,
    input wire [WIDTH-1:0] write_tag,
    output wire [WIDTH-1:0] read_tag
);
`ifdef PREGX_SPRITE_TAG_MLAB
    altdpram #(
        .intended_device_family("Cyclone V"), .ram_block_type("MLAB"),
        .width(WIDTH), .widthad(5), .numwords(32), .width_byteena(1),
        .rdaddress_reg("UNREGISTERED"), .rdcontrol_reg("UNREGISTERED"),
        .outdata_reg("UNREGISTERED"), .read_during_write_mode_mixed_ports("DONT_CARE")
    ) ram (
        .inclock(clk), .inclocken(1'b1), .outclock(1'b0), .outclocken(1'b1),
        .wren(we), .wraddress(write_addr), .data(write_tag), .byteena(1'b1),
        .rden(1'b1), .rdaddress(read_addr), .q(read_tag),
        .wraddressstall(1'b0), .rdaddressstall(1'b0), .aclr(1'b0), .sclr(1'b0)
    );
`else
    logic [WIDTH-1:0] tags[32];
    always_ff @(posedge clk)
        if (we) tags[write_addr]<=write_tag;
    assign read_tag=tags[read_addr];
`endif
endmodule
`default_nettype wire
