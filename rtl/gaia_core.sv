//------------------------------------------------------------------------------
// Gaiapolis: the platform-agnostic machine.
//
// Everything the board does, with the ROMs behind request/ack ports so the
// same module runs under Verilator with ideal memories and on the Pocket
// behind the SDRAM/PSRAM controllers. docs/hardware.md is the map.
//
// The sound board (gaia_sound.sv) mixes the two K054539s; the K054321's
// master volume and channel enables are applied here, so the bench's WAV and
// the Pocket's audio stage hear the same thing.
//------------------------------------------------------------------------------
`default_nettype none

module gaia_core #(
    parameter string HEXDIR = "rtl/data",
    parameter bit MYSTIC_INTRO_COMPAT = 1'b0, // declared workaround, default off
    parameter int    OBJ_BUILD_LINE = 240, // raster line at which the sprite list is built: the first of vblank
    parameter int    STEP_COST_BUS = 16,   // 68000 pacing (gaia_main)
    parameter int    STEP_COST_INT = 8
) (
    input  logic        clk,                // 96 MHz
    input  logic        reset,              // the machine
    input  logic        violent,
    input logic metam,
    input logic martial, maulers,
    output logic lvc_req,output logic[14:0]lvc_addr,
    input logic lvc_ack,input logic[63:0]lvc_q,
    output logic road_req,road_we,output logic[13:0]road_addr,
    output logic[1:0]road_be,output logic[15:0]road_wdata,
    input logic road_ack,input logic[15:0]road_q,
    input  logic        mystic,            // stable from video reset through session
    input  logic [15:0] mystic_p12, mystic_p34,
    input  logic [7:0] mystic_in0,
    input  logic        pause,              // stop machine enables, keep bus/raster/NV alive
    input  logic        pix_sync,           // pins the pixel phase to the platform's video clock (clk_enables)
    input  logic        vid_reset,          // the raster and clock enables only: the platform
                                            // keeps video running while the machine is held

    // program ROM, 3 MB as 1.5M x 16
    output logic        prog_req,
    output logic [22:1] prog_addr,
    input  logic        prog_ack,
    input  logic [15:0] prog_q,
    // tile ROM, 2 MB as 512K x 32
    output logic        tile_req,
    output logic [19:0] tile_addr,
    input  logic        tile_ack,
    input  logic [31:0] tile_q,
    input  logic [7:0] tile_fifth,
    // ROZ map ROM (gfx4, 640 KB) and character ROM (gfx3, 1.5 MB): byte address, 16-bit word back
    output logic        map_req,
    output logic [19:0] map_addr,
    input  logic        map_ack,
    input  logic [15:0] map_q,
    // the ROZ characters come in 64-word blocks (a tile, column-major),
    // streamed: see k053936_roz.sv
    output logic        blk_req,
    output logic [15:0] blk_addr,
    input  logic        blk_wr,
    input  logic  [5:0] blk_idx,
    input  logic [15:0] blk_data,
    input  logic        blk_ack,
    output logic  [3:0] roz_lead,       // lines the ROZ plane has in hand: the platform's arbiter yields the port by it
    // sprite ROM, 8 MB as 1M x 64
    output logic        spr_req,
    output logic [19:0] spr_addr,
    input  logic        spr_ack,
    input  logic [63:0] spr_q,
    input  logic [15:0] spr_fifth,
    // tile RAM (K056832 VRAM, 64K x 16), outside the core: request/ack,
    // byte-enabled writes; on the Pocket it is the SRAM
    output logic        vram_req,
    output logic        vram_we,
    output logic [15:0] vram_addr,
    output logic  [1:0] vram_be,
    output logic [15:0] vram_wdata,
    input  logic        vram_ack,
    input  logic [15:0] vram_q,
    // sound program ROM, 256 KB, and PCM ROM, 4 MB: byte ports
    output logic        snd_rom_req,
    output logic [17:0] snd_rom_addr,
    input  logic        snd_rom_ack,
    input  logic  [7:0] snd_rom_q,
    output logic        pcm_req,
    output logic [21:0] pcm_addr,
    input  logic        pcm_ack,
    input  logic  [7:0] pcm_q,

    // EEPROM array: load at start, read back to save
    input  logic        eep_ld_we,
    input  logic  [6:0] eep_ld_addr,
    input  logic  [7:0] eep_ld_wdata,
    output logic  [7:0] eep_ld_q,
    output logic        eep_dirty,

    // controls, active low as the board sees them (docs/hardware.md section 8)
    input  logic [15:0] in0_p1,
    input  logic  [7:0] in1,
    input  logic  [7:0] p2,

    // video, 8 MHz pixel rate on cen_pix
    output logic        cen_pix,
    output logic [23:0] rgb,
    output logic        hsync,
    output logic        vsync,
    output logic        de,
    output logic        hblank,
    output logic        vblank,

    // audio: a stereo sample on every snd_valid (48 kHz, clk/2000)
    output logic [15:0] snd_l,
    output logic [15:0] snd_r,
    output logic        snd_valid,

    // diagnostics
    output logic [23:0] dbg_addr,
    output logic [15:0] dbg_data,
    output logic  [1:0] dbg_busstate,
    output logic        dbg_step,
    output logic        dbg_irq5,
    output logic        dbg_overrun,
    output logic  [2:0] dbg_overrun_src,    // {tilemap, ROZ, sprites} still busy at that line start
    output logic [31:0] dbg_draw_objs, dbg_draw_rows, dbg_draw_cols, dbg_draw_pxw,   // the sprite renderer's running work counts
    output logic        dbg_spr_we,             // a CPU write into the sprite RAM
    output logic          dbg_roz_en,           // the ROZ plane's registers as the CPU left them (benches)
    output logic [127:0]  dbg_rozctrl,
    output logic  [31:0]  dbg_rozclip,
    output logic [383:0]  dbg_k55,
    output logic        dbg_unsupported,
    output logic        dbg_shadow_overlap,
    output logic  [9:0] dbg_objcount,
    output logic  [8:0] dbg_vcount,
    output logic [15:0] dbg_zpc,
    output logic        dbg_zstep,      // one pulse per Z80 opcode fetch
    output logic        dbg_zwait,      // the Z80 is being held by wait_n
    output logic        dbg_zwr,        // Z80 bus strobes with dbg_zpc as the address
    output logic        dbg_zrd,
    output logic  [7:0] dbg_zwdata
);
    // ------------------------------------------------------------ clocks
    logic cen_16m, cen_8m, cen_48k;
    // Static profile selection settles under the Pocket reset guard. Keep
    // dynamic reset, prestart and line_start on their original cycle.
    (* preserve, dont_merge *) logic roz_disabled, family_stream;
    always_ff @(posedge clk) begin
        roz_disabled <= mystic || violent || metam || martial;
        family_stream <= mystic || violent || metam || martial || maulers;
    end

    clk_enables u_cen (.clk(clk), .reset(vid_reset), .pix_sync(pix_sync), .mystic(mystic || metam || maulers), .cen_pix(cen_pix), .cen_16m(cen_16m), .cen_8m(cen_8m), .cen_48k(cen_48k));

    // ------------------------------------------------------------ timing
    logic        line_start, prestart, px_valid, vblank_rise, scanline_start;
    logic  [2:0] renderers_busy;
    logic  [8:0] render_line, px, hcount, vcount;
    gaia_video #(.REGISTERED_FAMILY(1)) u_vid (
        .family_registered(roz_disabled),
        .martial(martial),.maulers(maulers),.metam(metam),.violent(violent), .mystic(mystic), .scanline_start(scanline_start),
        .clk(clk), .reset(vid_reset), .cen_pix(cen_pix),
        .line_start(line_start), .render_line(render_line), .prestart(prestart),
        .renderers_busy(renderers_busy), .overrun(dbg_overrun), .overrun_src(dbg_overrun_src),
        .px(px), .px_valid(px_valid), .hcount(hcount), .vcount(vcount),
        .hsync(hsync), .vsync(vsync), .de(de), .hblank(hblank), .vblank(vblank), .vblank_rise(vblank_rise)
    );
    assign dbg_vcount = vcount;

    // ------------------------------------------------------- main board
    logic [15:0] k56regs [32], k56regsb [4], k38regs [16], rozctrl [16], rozclip [2], k47regs [8];
    logic  [7:0] k55regs [48], k46regs [8];
    logic        roz_enable;
    logic  [1:0] roz_rombank;
    logic        roz_line_req, roz_line_ack;
    logic [10:0] roz_line_addr;
    logic [15:0] roz_line_data;
    logic [15:0] vram_raddr, sram_q;
    logic        tvr_req, tvr_ack, vc_req, vc_we, vc_ack;
    logic [15:0] vc_addr, vc_wdata;
    logic  [1:0] vc_be;
    logic [10:0] sram_raddr, pal_raddr;
    logic [23:0] pal_q;
    logic        eep_di, eep_cs, eep_clk, eep_do, eep_ready;
    logic        snd_wr, snd_rd, snd_irq, col_wr, col_rd;
    logic  [3:0] snd_off;
    logic  [7:0] snd_wdata, snd_rdata, col_wdata, col_rdata;
    logic  [4:0] col_off;
    logic        cmap_req, cmap_ack, cchr_req, cchr_ack, ctrom_req, ctrom_ack, csrom_req, csrom_ack;
    logic [19:0] cmap_addr;
    logic [20:0] cchr_addr;
    logic [19:0] ctrom_addr;
    logic [19:0] csrom_addr;

    logic[7:0]k50regs[8];
    wire martial_dma_enable;
    wire lc_req,lc_we,lc_ack,road_ready,road_dma_busy;
    wire[12:0]lc_addr;wire[1:0]lc_be;wire[15:0]lc_wdata,lc_q;
    wire clrom_req,clrom_ack,rlrom_req,rlrom_ack;wire[14:0]clrom_addr,rlrom_addr;
    wire road_snapshot_begin,road_snapshot_active,road_snapshot_req,road_snapshot_allowed,road_snapshot_ack;
    wire[10:0]road_snapshot_addr;wire[15:0]road_snapshot_q;
    wire road_frame_tick=metam && scanline_start && vcount==9'd241;
    pregx_road_state u_road_state(.clk(clk),.reset(reset || !metam),
        .frame_tick(road_frame_tick),.reg4_dma(k50regs[4][1]),.initialized(road_ready),.dma_busy(road_dma_busy),
        .cpu_req(lc_req),.cpu_we(lc_we),.cpu_addr(lc_addr),.cpu_be(lc_be),.cpu_wdata(lc_wdata),.cpu_ack(lc_ack),.cpu_q(lc_q),
        .snapshot_begin(road_snapshot_begin),.snapshot_active(road_snapshot_active),.snapshot_req(road_snapshot_req),.snapshot_addr(road_snapshot_addr),
        .snapshot_allowed(road_snapshot_allowed),.snapshot_ack(road_snapshot_ack),.snapshot_q(road_snapshot_q),.page(),
        .mem_req(road_req),.mem_we(road_we),.mem_addr(road_addr),.mem_be(road_be),.mem_wdata(road_wdata),.mem_ack(road_ack),.mem_q(road_q));
    rom_arb2 #(.AW(15),.DW(64)) u_road_arb(.clk(clk),.reset(reset || !metam),
        .c0_req(rlrom_req),.c0_addr(rlrom_addr),.c0_ack(rlrom_ack),
        .c1_req(clrom_req),.c1_addr(clrom_addr),.c1_ack(clrom_ack),
        .m_req(lvc_req),.m_addr(lvc_addr),.m_ack(lvc_ack),.m_q(lvc_q),.q());

    gaia_main #(.HEXDIR(HEXDIR), .STEP_COST_BUS(STEP_COST_BUS), .STEP_COST_INT(STEP_COST_INT)) u_main (
        .clk(clk), .reset(reset), .pause(pause), .cen_16m(cen_16m),
        .martial(martial),.maulers(maulers),.martial_dma_enable(martial_dma_enable),.metam(metam),.lvc_cpu_stall(!road_ready || road_dma_busy),
        .lvc_req(lc_req),.lvc_we(lc_we),.lvc_addr(lc_addr),.lvc_be(lc_be),.lvc_wdata(lc_wdata),.lvc_ack(lc_ack),.lvc_q(lc_q),
        .k50regs(k50regs),.lvc_rom_req(clrom_req),.lvc_rom_addr(clrom_addr),.lvc_rom_ack(clrom_ack),.lvc_rom_q(lvc_q),
        .violent(violent), .mystic(mystic), .raster_start(scanline_start), .raster_line(vcount),
        .mystic_p12(mystic_p12), .mystic_p34(mystic_p34), .mystic_in0(mystic_in0),
        .trom_fifth(tile_fifth), .srom_fifth(spr_fifth), .dbg_irq2(), .dbg_irq4(), .dbg_rb_oob(),
        .rom_req(prog_req), .rom_addr(prog_addr), .rom_ack(prog_ack), .rom_q(prog_q),
        .map_req(cmap_req), .map_addr(cmap_addr), .map_ack(cmap_ack), .map_q(map_q),
        .chr_req(cchr_req), .chr_addr(cchr_addr), .chr_ack(cchr_ack), .chr_q(chr_q),
        .trom_req(ctrom_req), .trom_addr(ctrom_addr), .trom_ack(ctrom_ack), .trom_q(tile_q),
        .srom_req(csrom_req), .srom_addr(csrom_addr), .srom_ack(csrom_ack), .srom_q(spr_q),
        .vblank_rise(maulers ? vblank_rise : ol_done),
        .roz_line_req(roz_line_req),.roz_line_addr(roz_line_addr),.roz_line_ack(roz_line_ack),.roz_line_data(roz_line_data),
        .in0_p1(in0_p1), .in1(in1), .p2(p2),
        .eep_di(eep_di), .eep_cs(eep_cs), .eep_clk(eep_clk), .eep_do(eep_do), .eep_ready(eep_ready),
        .snd_wr(snd_wr), .snd_rd(snd_rd), .snd_off(snd_off), .snd_wdata(snd_wdata), .snd_rdata(snd_rdata),
        .snd_irq(snd_irq),
        .col_wr(col_wr), .col_rd(col_rd), .col_off(col_off), .col_wdata(col_wdata), .col_rdata(col_rdata),
        .k56regs(k56regs), .k56regsb(k56regsb), .k55regs(k55regs), .k38regs(k38regs),
        .rozctrl(rozctrl), .rozclip(rozclip), .roz_enable(roz_enable), .roz_rombank(roz_rombank),
        .k46regs(k46regs), .k47regs(k47regs),
        .vc_req(vc_req), .vc_we(vc_we), .vc_addr(vc_addr), .vc_be(vc_be), .vc_wdata(vc_wdata), .vc_ack(vc_ack), .vc_q(vram_q),
        .sram_raddr(sram_raddr), .sram_q(sram_q),
        .pal_raddr(pal_raddr), .pal_q(pal_q),
        .dbg_addr(dbg_addr), .dbg_data(dbg_data), .dbg_busstate(dbg_busstate), .dbg_step(dbg_step), .dbg_irq5(dbg_irq5),
        .dbg_spr_we(dbg_spr_we)
    );

    er5911 u_eep (
        .clk(clk), .reset(reset),
        .cs(eep_cs), .sclk(eep_clk), .di(eep_di), .dout(eep_do), .ready(eep_ready),
        .ld_we(eep_ld_we), .ld_addr(eep_ld_addr), .ld_wdata(eep_ld_wdata), .ld_q(eep_ld_q),
        .dirty(eep_dirty)
    );

    logic [6:0] snd_volume;
    logic [1:0] snd_active;
    logic       lat_wr;
    logic [1:0] lat_off;
    logic [7:0] lat_wdata, lat_rdata;
    k054321 u_latch (
        .clk(clk), .reset(reset),
        .m_wr(snd_wr), .m_rd(snd_rd), .m_off(snd_off), .m_wdata(snd_wdata), .m_rdata(snd_rdata),
        .s_wr(lat_wr), .s_off(lat_off), .s_wdata(lat_wdata), .s_rdata(lat_rdata),
        .volume(snd_volume), .active(snd_active)
    );

    logic [15:0] mix_l, mix_r;
    gaia_sound #(.HEXDIR(HEXDIR)) u_snd (
        .martial(martial),.maulers(maulers),.metam(metam),.violent(violent), .mystic(mystic),
        // ROM handshakes, delayed writes and the current PCM render drain on
        // clk; only CPU progression and new sample/timer ticks are suspended.
        .clk(clk), .reset(reset), .cen_8m(cen_8m && !pause), .cen_48k(cen_48k && !pause),
        .rom_req(snd_rom_req), .rom_addr(snd_rom_addr), .rom_ack(snd_rom_ack), .rom_q(snd_rom_q),
        .pcm_req(pcm_req), .pcm_addr(pcm_addr), .pcm_ack(pcm_ack), .pcm_q(pcm_q),
        .lat_wr(lat_wr), .lat_off(lat_off), .lat_wdata(lat_wdata), .lat_rdata(lat_rdata),
        .irq_pulse(snd_irq),
        .snd_l(mix_l), .snd_r(mix_r), .dbg_pc(dbg_zpc), .dbg_step(dbg_zstep), .dbg_wait(dbg_zwait),
        .dbg_wr(dbg_zwr), .dbg_rd(dbg_zrd), .dbg_wdata(dbg_zwdata)
    );

    k054000 u_col (
        .clk(clk), .reset(reset), .wr(col_wr), .off(col_off), .wdata(col_wdata), .rdata(col_rdata)
    );

    // ------------------------------------------------- derived config
    logic [7:0] tm_colorbase [4];
    always_comb for (int l = 0; l < 4; l++) tm_colorbase[l] = {k55regs[23 + l][3:0], 4'd0};
    wire [7:0] roz_palbase   = k55regs[28];
    // Maulers decodes the GX object palette index at granularity 8 before
    // the drawer combines its low five attribute bits and its 5bpp pen.
    wire [7:0] spr_colorbase = maulers ? {1'b0,k55regs[27][3:0],3'd0} :
                              (violent || metam) ? {k55regs[27][3:0],4'd0} :
                              (mystic || martial) ? {k55regs[27][2:0],5'd0} : {1'b0,k55regs[27][2:0],4'd0};
    wire [7:0] objset1       = k46regs[5];
    wire [15:0] opset        = k47regs[6];
    wire [15:0] k46offx      = {k46regs[0], k46regs[1]};
    wire [15:0] k46offy      = {k46regs[2], k46regs[3]};
    logic [2:0] shadowon;
    logic [7:0] shdpri [3];
    always_comb begin
        for (int t = 0; t < 3; t++) begin
            shadowon[t] = 1'b0;
            for (int c = 0; c < 3; c++) begin
                logic [8:0] d; d = k38regs[2 + t*3 + c][8:0];
                if (d[8] ? (d < 9'h1f9) : (d > 9'd7)) shadowon[t] = 1'b1;
            end
            shdpri[t] = k55regs[37 + t];
        end
    end

    // Primary K054338 set_alpha_level, Mystic invert_alpha(1).
    function automatic logic [9:0] alpha_level(input logic [1:0] e);
        logic [7:0] control;
        logic [4:0] level;
        case(e)
            2'd1: control=k38regs[13][7:0];
            2'd2: control=k38regs[14][15:8];
            2'd3: control=k38regs[14][7:0];
            default: control=8'd0;
        endcase
        level=martial ? control[4:0] : control[5] ? control[4:0] : (5'd31-control[4:0]);
        return e==2'd0 ? 10'd255 : {k38regs[15][1],control[5],level,level[4:2]};
    endfunction

    // ------------------------------------------------------- renderers
    logic tm_busy, roz_busy, dr_busy, ol_busy, ol_done, tm_unsup, roz_unsup, ol_overflow;
    logic [11:0] tm_pen [4]; logic [3:0] tm_opq;
    logic [1:0] tm_category[4], spr_effect;
    wire [1:0] tm_last_mix;
    logic compositor_busy, stream_order_valid, stream_order_ready, stream_order_deferred;
    logic [7:0] stream_order_priority;
    logic stream_valid,stream_ready,stream_shadow;
    logic [8:0] stream_x,compositor_tile_x;
    logic [11:0] stream_pen;
    logic [9:0] stream_level;
    logic [1:0] stream_table,stream_condition;
    logic [7:0] stream_z,stream_pri;
    logic [10:0] legacy_pal_addr,mystic_pal_addr;
    logic [23:0] legacy_rgb,mystic_rgb;
    logic early_tile_start;
    logic [8:0] early_tile_line;
    // Mystic tile L is prepared at native raster L-2. Sprite/RGB accumulation
    // for L follows at L-1, reading that completed tile bank while L+1 renders.
    // Native IRQ/raster/scanout coordinates and Gaiapolis scheduling stay fixed.
    always_ff @(posedge clk) begin
        early_tile_start<=1'b0;
        if(vid_reset) early_tile_line<='0;
        else if(scanline_start && family_stream && vcount>=(martial ? 9'd21 : (metam || maulers) ? 9'd15 : 9'd14) && vcount<=(martial ? 9'd246 : (metam || maulers) ? 9'd240 : 9'd239)) begin
            early_tile_start<=1'b1;early_tile_line<=vcount+(martial ? 9'd9 : 9'd2);
        end
    end
    logic [11:0] roz_pen;    logic roz_opq;
    logic spr_opq, spr_shadow; logic [11:0] spr_pen; logic [7:0] spr_pri, spr_shpri; logic [1:0] spr_shtab;
    logic  [9:0] list_idx, list_count; logic [31:0] list_q;
    logic [10:0] ol_sram_addr, dr_sram_addr;
    logic  [9:0] zoom_addr; logic [10:0] recip_addr; logic [23:0] zoom_q, recip_q;
    logic        rmap_req, rmap_ack, rtile_req, rtile_ack, rspr_req, rspr_ack;
    logic [15:0] chr_q;                 // the CPU's read-back word
    logic [19:0] rmap_addr;
    logic [18:0] rtile_addr;
    logic [19:0] rspr_addr;

    assign renderers_busy  = {tm_busy, metam ? lvc_row_busy : roz_busy, dr_busy | (family_stream && compositor_busy)};
    assign dbg_roz_en = roz_enable;
    always_comb begin
        for (int i = 0; i < 8; i++)  dbg_rozctrl[i*16 +: 16] = rozctrl[i];
        for (int i = 0; i < 2; i++)  dbg_rozclip[i*16 +: 16] = rozclip[i];
        for (int i = 0; i < 48; i++) dbg_k55[i*8 +: 8] = k55regs[i];
    end
    assign dbg_unsupported = tm_unsup | roz_unsup | ol_overflow;

    // The sprite table the renderers work from is a copy of the sprite RAM
    // taken at the first blanking line, as the K053246's DMA into the
    // K053247 does and as MAME's list is taken: the game writes its table
    // during the visible frame as well (350-550 words a frame in the intro
    // after a new game), and a renderer reading the live RAM line by line saw
    // entries half updated -- tiles of one sprite flickering with no line
    // lost. The copy takes 2,048 clocks; the list is built from it after
    // that, and the vblank interrupt follows the build (below).
    logic [15:0] sram_copy [2048];
    logic [15:0] scopy_q;
    logic [11:0] copy_i;
    logic        copying, copy_start;
    assign sram_raddr = copying ? copy_i[10:0] : 11'd0;      // the live RAM is read only by the copy
    wire [10:0] scopy_raddr = ol_busy ? ol_sram_addr : dr_sram_addr;
    always_ff @(posedge clk) begin
        scopy_q <= sram_copy[scopy_raddr];
        if (copying && copy_i != 12'd0) sram_copy[copy_i[10:0] - 11'd1] <= sram_q;   // sram_q lags the address a clock
    end
    logic obj_build, build_armed;
    // Mystic publishes object updates with K46 OBJSET1 bit4.  Sample the
    // active-video history at HS edges, as in the pinned MiSTer DMA source:
    // the second blanking HS may start a transfer only when DMA is enabled.
    // Reading on the first blanking line can consume an inhibited CPU batch.
    // Gaia retains its original line-triggered copy and IRQ5 relationship.
    logic obj_hs_previous;
    logic [1:0] obj_active_history;
    wire mystic_copy_trigger = objset1[4] && obj_active_history==2'b10 &&
                               hsync && !obj_hs_previous;
    always_ff @(posedge clk) begin
        obj_build <= 1'b0; copy_start <= 1'b0;
        if (reset) begin
            build_armed <= 1'b1; copying <= 1'b0; copy_i <= '0;
            obj_hs_previous <= 1'b0; obj_active_history <= 2'b00;
        end
        else begin
            obj_hs_previous <= hsync;
            if(hsync && !obj_hs_previous)
                obj_active_history <= {obj_active_history[0],!vblank};
            if (copy_start) begin copying <= 1'b1; copy_i <= '0; end
            else if (copying) begin
                if (copy_i == 12'd2048) begin copying <= 1'b0; obj_build <= 1'b1; end
                else copy_i <= copy_i + 12'd1;
            end
        end
        if (!reset && (mystic || violent)) begin
            if(mystic_copy_trigger) copy_start <= 1'b1;
        end else if (!reset && cen_pix) begin
            if ((!martial || martial_dma_enable) && (!maulers || objset1[4]) &&
                vcount == (martial ? 9'd247 : metam ? 9'd255 : maulers ? 9'd241 : 9'(OBJ_BUILD_LINE)) && hcount == 9'd0 && build_armed) begin
                copy_start <= 1'b1; build_armed <= 1'b0;
            end
            if (vcount != (martial ? 9'd247 : metam ? 9'd255 : maulers ? 9'd241 : 9'(OBJ_BUILD_LINE))) build_armed <= 1'b1;
        end
    end

    wire [3:0] tm_nonempty;
    // Martial publishes next-frame geometry during the active scan. Keep Y
    // in the same epoch as sram_copy; otherwise old raw coordinates combine
    // with the next global offset and split a single object across scanlines.
    // Other profiles keep the existing live register path. IRQ/DMA controls,
    // X and flip bits remain on their original paths.
    wire [15:0] render_k46offy;
    pregx_m5_sprite_y_epoch u_m5_sprite_y_epoch (
        .clk(clk), .reset(reset), .martial(martial), .copy_start(copy_start),
        .live_y(k46offy), .render_y(render_k46offy)
    );

    k056832_tilemap u_tm (
        .line_nonempty(tm_nonempty), .last_mix(tm_last_mix),
        .martial(martial),.maulers(maulers),.metam(metam),.violent(violent), .mystic(mystic), .rom_fifth(tile_fifth), .category(tm_category),
        .clk(clk), .reset(reset), .line_start(family_stream ? early_tile_start : line_start),
        .line(family_stream ? early_tile_line : render_line), .busy(tm_busy),
        .regs(k56regs), .colorbase(tm_colorbase),
        .vram_req(tvr_req), .vram_addr(vram_raddr), .vram_ack(tvr_ack), .vram_q(vram_q),
        .rom_req(rtile_req), .rom_addr(rtile_addr), .rom_ack(rtile_ack), .rom_q(tile_q),
        .px(family_stream ? compositor_tile_x : px), .pix(tm_pen), .opaque(tm_opq), .unsupported(tm_unsup)
    );
    ram_arb2 #(.AW(16), .DW(16)) u_vram_arb (
        .clk(clk), .reset(reset),
        .c0_req(tvr_req), .c0_we(1'b0), .c0_addr(vram_raddr), .c0_be(2'b11), .c0_wdata(16'd0), .c0_ack(tvr_ack),
        .c1_req(vc_req), .c1_we(vc_we), .c1_addr(vc_addr), .c1_be(vc_be), .c1_wdata(vc_wdata), .c1_ack(vc_ack),
        .m_req(vram_req), .m_we(vram_we), .m_addr(vram_addr), .m_be(vram_be), .m_wdata(vram_wdata), .m_ack(vram_ack)
    );
    rom_arb2 #(.AW(20), .DW(32)) u_tile_arb (
        .clk(clk), .reset(reset),
        .c0_req(rtile_req), .c0_addr({1'b0,rtile_addr}), .c0_ack(rtile_ack),
        .c1_req(ctrom_req), .c1_addr(ctrom_addr), .c1_ack(ctrom_ack),
        .m_req(tile_req), .m_addr(tile_addr), .m_ack(tile_ack), .m_q(tile_q), .q()
    );
    wire aux_cache_we,aux_line_we;
    wire [12:0] aux_cache_wa,aux_cache_ra;
    wire [15:0] aux_cache_wdata,aux_cache_q;
    wire [11:0] aux_line_wa,aux_line_ra,aux_line_wdata,aux_line_q;
    wire f_we,c_we,group_we,road_line_we;
    wire[10:0]f_wa,f_ra;wire[15:0]f_wdata,f_q;
    wire[8:0]c_wa,c_ra,group_wa,group_ra;
    wire[52:0]c_wdata,c_q;wire[79:0]group_wdata,group_q;
    wire[11:0]road_line_wa,road_line_ra;wire[8:0]road_line_wdata,road_line_q;
    wire lvc_busy,lvc_row_busy,lvc_opq;wire[10:0]lvc_pen;
    // Gaia and road are exclusive owners of the same sixteen M10K banks.
    pregx_video_ram u_aux_ram(
        .clk(clk),.metam(metam),
        .g_we(aux_cache_we),.g_wa(aux_cache_wa),.g_ra(aux_cache_ra),
        .g_wdata(aux_cache_wdata),.g_q(aux_cache_q),
        .f_we(f_we),.f_wa(f_wa),.f_ra(f_ra),.f_wdata(f_wdata),.f_q(f_q),
        .c_we(c_we),.c_wa(c_wa),.c_ra(c_ra),.c_wdata(c_wdata),.c_q(c_q),
        .cache_we(group_we),.cache_wa(group_wa),.cache_ra(group_ra),.cache_wdata(group_wdata),.cache_q(group_q),
        .g_lb_we(aux_line_we),.g_lb_wa(aux_line_wa),.g_lb_ra(aux_line_ra),
        .g_lb_wdata(aux_line_wdata),.g_lb_q(aux_line_q),
        .r_lb_we(road_line_we),.r_lb_wa(road_line_wa),.r_lb_ra(road_line_ra),.r_lb_wdata(road_line_wdata),.r_lb_q(road_line_q)
    );
    k053250_lvc #(.RUN_AHEAD(1'b1),.EXTERNAL_VIDEO(1'b1),.EXTERNAL_STATE(1'b1),.COMPOSITOR_READ(1'b1)) u_lvc(
        .clk(clk),.reset(reset || !metam),.regs(k50regs),
        .cpu_we(1'b0),.cpu_addr(13'd0),.cpu_be(2'd0),.cpu_wdata(16'd0),.cpu_rq(),.dma_busy(),
        .frame_tick(road_frame_tick),.latch(copy_start && metam),
        .line_start(line_start && metam),.line(render_line),.busy(lvc_busy),.row_busy(lvc_row_busy),
        .rom_req(rlrom_req),.rom_addr(rlrom_addr),.rom_ack(rlrom_ack),.rom_q(lvc_q),
        .palbase(k55regs[28]),.px(compositor_tile_x),.pix(lvc_pen),.opaque(lvc_opq),
        .external_dma_busy(road_dma_busy),.snapshot_allowed(road_snapshot_allowed),.snapshot_begin(road_snapshot_begin),
        .snapshot_active(road_snapshot_active),.snapshot_req(road_snapshot_req),.snapshot_addr(road_snapshot_addr),.snapshot_ack(road_snapshot_ack),.snapshot_q(road_snapshot_q),
        .f_we(f_we),.f_wa(f_wa),.f_ra(f_ra),.f_wdata(f_wdata),.f_q(f_q),
        .c_we(c_we),.c_wa(c_wa),.c_ra(c_ra),.c_wdata(c_wdata),.c_q(c_q),
        .group_we(group_we),.group_wa(group_wa),.group_ra(group_ra),.group_wdata(group_wdata),.group_q(group_q),
        .line_we(road_line_we),.line_wa(road_line_wa),.line_ra(road_line_ra),.line_wdata(road_line_wdata),.line_q(road_line_q));
    k053936_roz #(.EXTERNAL_RAM(1'b1)) u_roz (
        .maulers(maulers),.line_ram_req(roz_line_req),.line_ram_addr(roz_line_addr),
        .line_ram_ack(roz_line_ack),.line_ram_data(roz_line_data),
        .cache_we(aux_cache_we),.cache_wa(aux_cache_wa),.cache_ra(aux_cache_ra),
        .cache_wdata(aux_cache_wdata),.cache_q(aux_cache_q),
        .line_we(aux_line_we),.line_wa(aux_line_wa),.line_ra(aux_line_ra),
        .line_wdata(aux_line_wdata),.line_q(aux_line_q),
        .clk(clk), .reset(reset || roz_disabled), .prestart(prestart && !roz_disabled), .line_start(line_start && !roz_disabled), .line(render_line), .busy(roz_busy), .lead(roz_lead),
        .ctrl(rozctrl), .clip(rozclip), .roz_enable(roz_enable), .palbase(roz_palbase),
        .map_req(rmap_req), .map_addr(rmap_addr), .map_ack(rmap_ack), .map_q(map_q),
        .blk_req(rblk_req), .blk_addr(rblk_addr), .blk_wr(rblk_wr), .blk_idx(blk_idx), .blk_data(blk_data), .blk_ack(rblk_ack),
        .px(maulers ? compositor_tile_x : px), .pix(roz_pen), .opaque(roz_opq), .unsupported(roz_unsup)
    );
    rom_arb2 #(.AW(20), .DW(16)) u_map_arb (
        .clk(clk), .reset(reset),
        .c0_req(rmap_req), .c0_addr(rmap_addr), .c0_ack(rmap_ack),
        .c1_req(cmap_req), .c1_addr(cmap_addr), .c1_ack(cmap_ack),
        .m_req(map_req), .m_addr(map_addr), .m_ack(map_ack), .m_q(map_q), .q()
    );
    // The block port is shared by the renderer (client 0) and the CPU's
    // character read-back window (client 1), which reads one word: its
    // adapter fetches the word's tile and keeps the word it wants. The
    // stream reaches only the client that owns the port.
    logic        rblk_req, rblk_wr, rblk_ack, cblk_req, cblk_wr, cblk_ack;
    logic [15:0] rblk_addr, cblk_addr;
    logic        blk_busy, blk_sel;
    always_ff @(posedge clk) begin
        if (reset) begin blk_busy <= 1'b0; blk_sel <= 1'b0; end
        else if (!blk_busy) begin
            if (rblk_req)      begin blk_busy <= 1'b1; blk_sel <= 1'b0; end
            else if (cblk_req) begin blk_busy <= 1'b1; blk_sel <= 1'b1; end
        end else if (blk_ack || !(blk_sel ? cblk_req : rblk_req)) blk_busy <= 1'b0;
    end
    assign blk_req  = blk_busy && (blk_sel ? cblk_req : rblk_req);
    assign blk_addr = blk_sel ? cblk_addr : rblk_addr;
    assign rblk_ack = blk_busy && !blk_sel && blk_ack;
    assign cblk_ack = blk_busy &&  blk_sel && blk_ack;
    assign rblk_wr  = blk_busy && !blk_sel && blk_wr;
    assign cblk_wr  = blk_busy &&  blk_sel && blk_wr;
    // the CPU's word: image word w = tile*64 + row*4 + column -> tile
    // w[19:6], streamed index {column, row} = {w[1:0], w[5:2]}
    logic [5:0]  cblk_row;
    logic [15:0] cblk_word;
    logic        cblk_run;
    assign cblk_addr = maulers ? {2'b00,cchr_addr[20:8],cchr_addr[3]} : {2'b00,cchr_addr[20:7]};
    always_ff @(posedge clk) begin
        cchr_ack <= 1'b0;
        if (reset) begin cblk_req <= 1'b0; cblk_run <= 1'b0; end
        else if (!cblk_run) begin
            if (cchr_req && !cchr_ack) begin
                cblk_req <= 1'b1;
                cblk_row <= maulers ? {cchr_addr[2:0],cchr_addr[7:5]} : {cchr_addr[2:1],cchr_addr[6:3]};
                cblk_run <= 1'b1;
            end
        end else begin
            if (cblk_wr && blk_idx == cblk_row) cblk_word <= blk_data;
            if (cblk_ack) begin cblk_req <= 1'b0; cblk_run <= 1'b0; cchr_ack <= 1'b1; end
            else if (!cchr_req) begin cblk_req <= 1'b0; cblk_run <= 1'b0; end
        end
    end
    assign chr_q = cblk_word;
    logic  [9:0] ol_zoom_addr, dr_zoom_addr;
    logic  [7:0] yr_addr; logic [21:0] yr_q; wire [2:0] yr_geometry_key;
    assign zoom_addr = ol_busy ? ol_zoom_addr : dr_zoom_addr;
    k053247_objlist #(.INTRO_COMPAT(MYSTIC_INTRO_COMPAT)) u_ol (
        .martial_internal_priority(|k55regs[19][7:4]),.martial_priority(k55regs[15]),
        .intro_postportrait(mystic && k55regs[13]==8'h50 && k55regs[14]==8'h90),
        .martial(martial),.maulers(maulers),.metam(metam),.violent(violent), .mystic(mystic),
        .stream_enable(family_stream),.shdprisel(k55regs[41][5:0]),
        .clk(clk), .reset(reset), .start(obj_build), .done(ol_done), .busy(ol_busy),
        .opset(opset), .objset1(objset1), .shadowon(shadowon), .shdpri(shdpri), .k46_offy(render_k46offy),
        .zoom_addr(ol_zoom_addr), .zoom_q(zoom_q), .yr_addr(yr_addr), .yr_q(yr_q), .yr_geometry_key(yr_geometry_key),
        .ram_addr(ol_sram_addr), .ram_q(scopy_q),
        .list_idx(list_idx), .list_q(list_q), .count(list_count), .overflow(ol_overflow)
    );
    assign dbg_objcount = list_count;
    sprite_tables #(.HEXDIR(HEXDIR)) u_tab (
        .clk(clk), .zoom_addr(zoom_addr), .zoom_q(zoom_q), .recip_addr(recip_addr), .recip_q(recip_q)
    );
    k053247_draw u_dr (
        .martial(martial),.maulers(maulers),.metam(metam),.violent(violent), .mystic(mystic), .rom_fifth(spr_fifth), .out_effect(spr_effect),
        .stream_enable(1'b1),.order_valid(stream_order_valid),.order_priority(stream_order_priority),
        .order_deferred(stream_order_deferred),.order_ready(stream_order_ready),
        .fragment_valid(stream_valid),.fragment_ready(stream_ready),.fragment_x(stream_x),
        .fragment_pen(stream_pen),.fragment_level(stream_level),.fragment_shadow(stream_shadow),
        .fragment_table(stream_table),.fragment_condition(stream_condition),
        .fragment_z(stream_z),.fragment_pri(stream_pri),
        .alpha1(alpha_level(2'd1)),
        .alpha2(alpha_level(2'd2)),
        .alpha3(alpha_level(2'd3)),
        .clk(clk), .reset(reset), .line_start(line_start), .line(metam ? render_line-9'd2 : render_line), .busy(dr_busy),
        .k46r5(objset1), .k46_offx(k46offx), .k46_offy(render_k46offy), .opset(opset), .colorbase(spr_colorbase),
        .list_idx(list_idx), .list_q(list_q), .list_count(list_count), .yr_addr(yr_addr), .yr_q(yr_q), .yr_geometry_key(yr_geometry_key),
        .ram_addr(dr_sram_addr), .ram_q(scopy_q),
        .rom_req(rspr_req), .rom_addr(rspr_addr), .rom_ack(rspr_ack), .rom_q(spr_q),
        .zoom_addr(dr_zoom_addr), .zoom_q(zoom_q), .recip_addr(recip_addr), .recip_q(recip_q),
        .px(px), .out_opaque(spr_opq), .out_pen(spr_pen), .out_pri(spr_pri),
        .out_shadow(spr_shadow), .out_shtab(spr_shtab), .out_shpri(spr_shpri),
        .shadow_overlap(dbg_shadow_overlap),
        .dbg_objs(dbg_draw_objs), .dbg_rows(dbg_draw_rows), .dbg_cols(dbg_draw_cols), .dbg_pxw(dbg_draw_pxw)
    );
    rom_arb2 #(.AW(20), .DW(64)) u_spr_arb (
        .clk(clk), .reset(reset),
        .c0_req(rspr_req), .c0_addr(rspr_addr), .c0_ack(rspr_ack),
        .c1_req(csrom_req), .c1_addr(csrom_addr), .c1_ack(csrom_ack),
        .m_req(spr_req), .m_addr(spr_addr), .m_ack(spr_ack), .m_q(spr_q), .q()
    );
    k055555_mixer u_mx (
        .clk(clk), .reset(reset), .cen_pix(cen_pix),
        .tm_pen(tm_pen), .tm_opq(tm_opq & {4{px_valid}}), .roz_pen(roz_pen), .roz_opq(roz_opq & px_valid),
        .spr_opq(spr_opq & px_valid), .spr_pen(spr_pen), .spr_pri(spr_pri),
        .spr_shadow(spr_shadow & px_valid), .spr_shtab(spr_shtab), .spr_shpri(spr_shpri),
        .k55regs(k55regs), .k38regs(k38regs), .roz_enable(roz_enable),
        .pal_addr(legacy_pal_addr), .pal_q(pal_q), .rgb(legacy_rgb)
    );
    // The inactive family is already held in reset below. Forward the raster
    // pulse directly: qualifying it again puts the static profile decode in
    // the RGB ready -> tile/road RAM read-lookahead path.
    pregx_mystic_compositor u_mystic_rgb(
        .clk(clk),.reset(reset || !family_stream),.martial(martial),.maulers(maulers),.metam(metam),
        .road_pen(maulers ? roz_pen[10:0] : lvc_pen),.road_opaque(maulers ? roz_opq : lvc_opq),
        .road_ready(maulers ? !roz_busy : !lvc_row_busy),.roz_enable(roz_enable),.violent(violent),.line_start(line_start),
        .k55regs(k55regs),.k38regs(k38regs),
        .alpha1(alpha_level(2'd1)),.alpha2(alpha_level(2'd2)),.alpha3(alpha_level(2'd3)),
        .sprite_busy(dr_busy),.order_valid(stream_order_valid),.order_priority(stream_order_priority),
        .order_deferred(stream_order_deferred),.order_ready(stream_order_ready),
        .fragment_valid(stream_valid),.fragment_ready(stream_ready),.fragment_x(stream_x),
        .fragment_pen(stream_pen),.fragment_level(stream_level),.fragment_shadow(stream_shadow),
        .fragment_table(stream_table),.fragment_condition(stream_condition),
        .fragment_z(stream_z),.fragment_pri(stream_pri),
        .tile_x(compositor_tile_x),.tile_pen(tm_pen),.tile_opaque(tm_opq),.tile_nonempty(tm_nonempty),.tile_category(tm_category), .last_mix(tm_last_mix),
        .palette_addr(mystic_pal_addr),.palette_q(pal_q),.scan_x(px),.rgb(mystic_rgb),.busy(compositor_busy)
    );
    assign pal_raddr=family_stream ? mystic_pal_addr : legacy_pal_addr;
    assign rgb=family_stream ? mystic_rgb : legacy_rgb;

    // K054321 master volume, 2^((v - 40) / 10) as Q4.12 from the table, and
    // the active bits gating the channels; saturated to 16 bits
    logic [15:0] k321_vol [128];
    initial $readmemh({HEXDIR, "/k321_vol.hex"}, k321_vol);
    wire [15:0] snd_gain = k321_vol[snd_volume];
    function automatic logic [15:0] sat16(input logic signed [32:0] v);
        if (v > 33'sd32767)  return 16'h7fff;
        if (v < -33'sd32768) return 16'h8000;
        return v[15:0];
    endfunction
    // three steps a sample -- the chips' sum, the gain product, the cap --
    // since the sum, multiply and saturate in one cycle were a -0.8 ns path
    logic signed [15:0] mix_l_r, mix_r_r;
    logic signed [32:0] prod_l, prod_r;
    logic         [2:0] snd_stage;
    always_ff @(posedge clk) begin
        snd_stage <= {snd_stage[1:0], cen_48k};
        if (cen_48k) begin mix_l_r <= mix_l; mix_r_r <= mix_r; end
        if (snd_stage[0]) begin
            prod_l <= $signed(mix_l_r) * $signed({1'b0, snd_gain});
            prod_r <= $signed(mix_r_r) * $signed({1'b0, snd_gain});
        end
        if (snd_stage[1]) begin
            snd_l <= snd_active[1] ? sat16(prod_l >>> 12) : '0;
            snd_r <= snd_active[0] ? sat16(prod_r >>> 12) : '0;
        end
        snd_valid <= snd_stage[2];
    end

    /* verilator lint_off UNUSEDSIGNAL */
    wire unused = ^{k56regsb[0], k56regsb[1], k56regsb[2], k56regsb[3], roz_rombank, col_rd,
                    ol_done, px_valid, vblank_rise, cchr_addr[0]};
    /* verilator lint_on UNUSEDSIGNAL */
endmodule

// Snapshot metadata for the existing immutable Martial sprite-RAM copy.
// Capture on the same copy_start edge; list build follows the 2048-word copy.
// This is a Pocket pipeline coherence rule, not a change to board IRQ timing.
module pregx_m5_sprite_y_epoch (
    input wire clk, reset, martial, copy_start,
    input wire [15:0] live_y,
    output wire [15:0] render_y
);
    logic [15:0] copied_y;
    always_ff @(posedge clk) begin
        if (reset || !martial) copied_y <= 16'd0;
        else if (copy_start) copied_y <= live_y;
    end
    assign render_y = martial ? copied_y : live_y;
endmodule
