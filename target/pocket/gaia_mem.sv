//------------------------------------------------------------------------------
// Pocket memory subsystem for the Gaiapolis core: the 20 MB ROM image behind
// the core's request/ack ports (docs/hardware.md section 11).
//
//   SDRAM        tiles     2 MB   byte 0x000000    2-word bursts
//                PCM       4 MB   byte 0x200000    single words, one byte used
//                sprites   8 MB   byte 0x600000    4-word bursts
//                ROZ chars 1.5 MB byte 0xE00000    16-word bursts: a tile's word
//                                                  column, stored column-major
//                                                  within the tile at load time
//   CRAM0 (PSRAM) ROZ map   640 KB word 0x0C0000    single words
//   CRAM1 (PSRAM) 68000 program 3 MB word 0x000000 single words
//                Z80 program 256 KB word 0x180000  single words, one byte used
//   SRAM         K056832 tile RAM, 64K x 16     single words, byte-enabled writes
//
// Mystic uses compact tile5/sprite10 records, SDRAM byte bases0/280000/680000
// for tile/PCM/sprite. Its image layout is documented in docs/M2_MEMORY_LAYOUT.md.
// The profile must remain stable from init through download and request drain.
//
// Every memory holds big-endian 16-bit words: image byte 2k is the high byte
// of word k, byte 2k+1 the low byte -- the packing sim/tb_system.cpp uses, so
// the core sees the same words either way.
//
// The core's ports are level requests with a one-cycle ack that carries the
// data; a client may withdraw a request before its ack (a renderer restarting
// on a new line does), so every port here finishes the access it started and
// acks only if the same request is still standing.
//------------------------------------------------------------------------------
`default_nettype none

module gaia_mem #(
    parameter int TEST_SHRINK = 0       // the memory test reads 1/2^n of each region (benches)
) (
    input  logic        clk,            // 96 MHz
    input  logic        clk_sdram,      // 96 MHz, phase-shifted, drives the SDRAM clock pin
    input  logic        violent,
    input logic metam,
    input logic martial, maulers,
    input logic lvc_req,input logic[14:0]lvc_addr,
    output logic lvc_ack,output wire[63:0]lvc_q,
    input logic road_req,road_we,input logic[13:0]road_addr,
    input logic[1:0]road_be,input logic[15:0]road_wdata,
    output wire road_ack,output wire[15:0]road_q,
    input  logic        mystic,         // profile stable from init through download/run
    input  logic        init,           // hardware reset: re-initialise the SDRAM
    output logic        ready,
    // the built-in memory test (mem_test below): started by test_start while
    // the core is in reset; the platform keeps the core there while test_run
    input  logic        test_start,
    output logic        test_run, test_done,
    output logic  [6:0] test_ok,        // per region: prog, snd, tile, chr, map, pcm, spr -- read back == loaded
    output logic  [6:0] test_mask,      // applicable regions: Gaia7f, Mystic67 (no ROZ)
    output logic  [6:0] test_stable,    // per region: the second pass read the same as the first
    output logic        vram_ok,
    output logic  [3:0] vram_bad,       // tile RAM words that read back wrong, saturating
    input  logic        rd_late,        // SDRAM diagnostics (Pocket menu)
    input  logic        burst_slow,
    input  logic        ps_slow,        // PSRAM reads captured two clocks later (Pocket menu)
    input  logic        sram_slow,      // SRAM reads captured one clock later (Pocket menu)
    input  logic        sram_slow_wr,   // SRAM writes: WE low three clocks, data held two (Pocket menu)

    // the ROM image arriving from the Pocket, a byte at an image offset
    input  logic        dl_we,
    input  logic [24:0] dl_addr,
    input  logic  [7:0] dl_data,
    output logic        eep_we,         // the 128-byte EEPROM default at the end of the image
    output logic  [6:0] eep_addr,
    output logic  [7:0] eep_data,

    // core ports
    input  logic        prog_req,  input  logic [22:1] prog_addr, output logic prog_ack, output logic [15:0] prog_q,
    input  logic        tile_req,  input  logic [19:0] tile_addr, output logic tile_ack, output logic [31:0] tile_q,
    output logic  [7:0] tile_fifth,    // fifth plane for the same acknowledged row
    output logic [15:0] spr_fifth,     // pixels0..7 high byte,8..15 low byte
    input  logic        map_req,   input  logic [19:0] map_addr,  output logic map_ack,  output logic [15:0] map_q,
    input  logic        blk_req,   input  logic [15:0] blk_addr,  output logic blk_wr,   output logic  [5:0] blk_idx,
    output logic [15:0] blk_data,  output logic        blk_ack,
    input  logic  [3:0] roz_lead,       // lines the ROZ plane has in hand (its renderer's `lead`)
    input  logic        spr_req,   input  logic [19:0] spr_addr,  output logic spr_ack,  output logic [63:0] spr_q,
    input  logic        snd_req,   input  logic [17:0] snd_addr,  output logic snd_ack,  output logic  [7:0] snd_q,
    input  logic        pcm_req,   input  logic [21:0] pcm_addr,  output logic pcm_ack,  output logic  [7:0] pcm_q,
    // the tile RAM: the core's request/ack port, byte-enabled writes
    input  logic        vram_req,  input  logic        vram_we,   input  logic [15:0] vram_addr,
    input  logic  [1:0] vram_be,   input  logic [15:0] vram_wdata, output logic vram_ack, output logic [15:0] vram_q,

    // SDRAM pins
    inout  wire  [15:0] dram_dq,
    output logic [12:0] dram_a,
    output logic  [1:0] dram_ba,
    output logic  [1:0] dram_dqm,
    output logic        dram_clk, dram_cke, dram_ras_n, dram_cas_n, dram_we_n,
    // PSRAM pins
    output logic [21:16] cram0_a, inout wire [15:0] cram0_dq, input logic cram0_wait,
    output logic        cram0_clk, cram0_adv_n, cram0_cre, cram0_ce0_n, cram0_ce1_n, cram0_oe_n, cram0_we_n, cram0_ub_n, cram0_lb_n,
    output logic [21:16] cram1_a, inout wire [15:0] cram1_dq, input logic cram1_wait,
    output logic        cram1_clk, cram1_adv_n, cram1_cre, cram1_ce0_n, cram1_ce1_n, cram1_oe_n, cram1_we_n, cram1_ub_n, cram1_lb_n,
    // SRAM pins
    output logic [16:0] sram_a, inout wire [15:0] sram_dq,
    output logic        sram_oe_n, sram_we_n, sram_ub_n, sram_lb_n
);
    // image layout (byte offsets), gaiapolis.mra
    localparam [24:0] IMG_PROG = 25'h0000000, IMG_SND  = 25'h0300000, IMG_TILE = 25'h0340000;
    localparam [24:0] IMG_CHR  = 25'h0540000, IMG_MAP  = 25'h06C0000, IMG_PCM  = 25'h0760000;
    localparam [24:0] IMG_SPR  = 25'h0B60000, IMG_EEP  = 25'h1360000, IMG_END  = 25'h1360080;
    // SDRAM word addresses
    localparam [24:1] SD_TILE = 24'h000000, SD_PCM = 24'h100000, SD_SPR = 24'h300000, SD_ROZ = 24'h700000;
    // M2 compact Mystic image: native five-byte tiles / ten-byte sprites.
    localparam [24:0] M_SND = 25'h0200000, M_TILE = 25'h0240000,
        M_PCM = 25'h04C0000, M_SPR = 25'h08C0000, M_EEP = 25'h0DC0000;
    localparam [24:1] SD_M_PCM = 24'h140000, SD_M_SPR = 24'h340000;
    localparam [24:0] MM_MAP = 25'h12c0000, MM_CHR = 25'h1340000, MM_EEP = 25'h14c0000;
    localparam [24:1] SD_MM_ROZ = 24'h900000;
    (* preserve, dont_merge *) logic [24:0] image_snd, image_tile, image_end;
    (* preserve, dont_merge *) logic load_mystic,load_road,load_metam,load_martial,load_maulers;
    wire compact_image = mystic || violent || metam || martial || maulers;
    // Profile identification finishes in the prefix, long before the first
    // profile-dependent boundary. Capture static bounds outside loader decode.
    always_ff @(posedge clk) begin
        image_snd <= compact_image ? M_SND : IMG_SND;
        image_tile <= compact_image ? M_TILE : IMG_TILE;
        image_end <= maulers ? MM_EEP+25'h80 : martial ? 25'h12c0080 : metam ? 25'h1280080 : violent ? 25'h1240080 : mystic ? (M_EEP+25'h80) : IMG_END;
        load_mystic<=mystic || martial || maulers;load_martial<=martial;load_maulers<=maulers;load_road<=violent || metam;load_metam<=metam;
    end
    assign test_mask = metam ? 7'h6f : (mystic || violent || martial) ? 7'h67 : 7'h7f;
    // PSRAM word addresses
    localparam [22:0] PS_CHR = 23'h000000, PS_MAP = 23'h0C0000, PS_PROG = 23'h000000, PS_SND = 23'h180000;

    // ------------------------------------------------------------ download
    // The APF loader delivers at most one byte per 8 clocks. A PSRAM write
    // costs about 13, so consecutive even/odd bytes are paired into one
    // 16-bit word write before a small FIFO that absorbs the loader's
    // bursts; the dispatcher behind it routes each entry to its memory as a
    // byte-enabled word write. A lone even byte waits for its partner (the
    // bridge delivers aligned 4-byte words, so the partner is next) and is
    // flushed alone if none arrives.
    logic        dl_we_d;
    logic        pend_v;
    logic [24:0] pend_a;
    logic  [7:0] pend_d, pend_age;
    wire         nb = dl_we && !dl_we_d;                // a new byte this clock
    // Include the existing reset exclusion in the admission function so
    // the late loader byte can share its final LUT with the RAM write gate.
    // Payload selection and every actual write/pointer transition are unchanged.
    wire wf_push = !init && pend_v && (nb || (&pend_age));
    // wf_in is consumed only when wf_push admits an actual RAM write.
    // Keep its address/high byte unconditional: zeroing all 42 inactive bits
    // unnecessarily shares a wide payload gate with the late write enable.
    // Every admitted pair/single payload is identical to the original loader.
    wire paired = nb && pend_v && dl_addr == {pend_a[24:1], 1'b1};
    wire [41:0] wf_in = {pend_a[24:1],
                        paired ? 2'b11 : (pend_a[0] ? 2'b01 : 2'b10),
                        pend_d, paired ? dl_data : pend_d};
    // Register the admitted word before its high-fanout MLAB write enable.
    // FIFO availability moves one clock later; byte pairing/order/data do
    // not change. Reset cancels an uncommitted staged word with the FIFO.
    logic wf_commit;
    logic [41:0] wf_commit_data;
    always_ff @(posedge clk) begin
        wf_commit <= !init && wf_push;
        wf_commit_data <= wf_in;
    end

    (* ramstyle = "no_rw_check" *) logic [41:0] wfifo [64];   // the head is never the entry being written
    logic  [6:0] wf_wp, wf_rp;
    wire         wf_empty = (wf_wp == wf_rp);
    wire [41:0]  wf_head  = wfifo[wf_rp[5:0]];
    // the head is taken into a register before it is decoded: read straight
    // from the RAM, the region compares reached back into the read pointer
    // (a 0.4 ns miss at the cold corner)
    logic [41:0] hd;
    wire [24:1]  wa       = hd[41:18];
    wire [19:0]  wchr     = 20'(wa - IMG_CHR[24:1]);   // word within the character region
    wire  [1:0]  wbe      = hd[17:16];
    wire [15:0]  wd       = hd[15:0];

    typedef enum logic [2:0] { W_IDLE, W_DEC, W_SDRAM, W_PS0, W_PS1, W_EEP, W_DROP } wst_t;
    wst_t wst;

    // SDRAM write client (client 1) and PSRAM writer ports
    logic        sd_wr_req, sd_wr_ack;
    logic [24:1] sd_wr_addr;
    logic        ps0_wr_req, ps0_wr_ack, ps1_wr_req, ps1_wr_ack;
    logic [22:0] ps_wr_addr;
    // Retire only from registered dispatcher states. In particular a
    // rejected address must not feed the MLAB read pointer through decode.
    wire wf_retire = (wst == W_DROP) || (wst == W_EEP) ||
                     (wst == W_SDRAM && sd_wr_ack) ||
                     (wst == W_PS0 && ps0_wr_ack) || (wst == W_PS1 && ps1_wr_ack);

    always_ff @(posedge clk) begin
        dl_we_d <= dl_we;
        eep_we  <= 1'b0;
        if (init) begin
            wf_wp <= '0; wf_rp <= '0; wst <= W_IDLE; pend_v <= 1'b0; pend_age <= '0;
            sd_wr_req <= 1'b0; ps0_wr_req <= 1'b0; ps1_wr_req <= 1'b0;
        end else begin
            // pairing stage
            if (nb) begin
                if (pend_v && dl_addr == {pend_a[24:1], 1'b1}) pend_v <= 1'b0;
                else begin pend_v <= 1'b1; pend_a <= dl_addr; pend_d <= dl_data; pend_age <= '0; end
            end else if (pend_v) begin
                if (pend_age == 8'hff) pend_v <= 1'b0; else pend_age <= pend_age + 8'd1;
            end
            if (wf_commit) begin            // never full: entries arrive at most one per 16 clocks
                wfifo[wf_wp[5:0]] <= wf_commit_data;
                wf_wp <= wf_wp + 7'd1;
            end
            if (wf_retire) wf_rp <= wf_rp + 7'd1;
            case (wst)
                W_IDLE: if (!wf_empty) begin hd <= wf_head; wst <= W_DEC; end
                W_DEC: begin
                    if (wa[24:20] < image_snd[24:20]) begin         // both limits aligned to 1MiB
                        ps_wr_addr <= PS_PROG + 23'(wa); ps1_wr_req <= 1'b1; wst <= W_PS1;
                    end else if (wa[24:18] < image_tile[24:18]) begin // both limits aligned to 256KiB
                        ps_wr_addr <= PS_SND + 23'(wa - image_snd[24:1]); ps1_wr_req <= 1'b1; wst <= W_PS1;
                    end else if (load_road) begin
                        if(wa < 24'h320000) begin sd_wr_addr<=wa-M_TILE[24:1];sd_wr_req<=1'b1;wst<=W_SDRAM;end
                        else if(wa < 24'h520000) begin sd_wr_addr<=24'h200000+(wa-24'h320000);sd_wr_req<=1'b1;wst<=W_SDRAM;end
                        else if(wa < 24'h920000) begin sd_wr_addr<=24'h400000+(wa-24'h520000);sd_wr_req<=1'b1;wst<=W_SDRAM;end
                        else if(load_metam && wa<24'h940000) begin sd_wr_addr<=24'h800000+(wa-24'h920000);sd_wr_req<=1'b1;wst<=W_SDRAM;end
                        else if(wa < image_end[24:1]) begin eep_we<=wbe[1];eep_addr<={wa[6:1],1'b0};eep_data<=wd[15:8];wst<=W_EEP;end
                        else wst <= W_DROP;
                    end else if (load_mystic) begin
                        if (wa < M_PCM[24:1]) begin
                            sd_wr_addr <= SD_TILE + (wa - M_TILE[24:1]); sd_wr_req <= 1'b1; wst <= W_SDRAM;
                        end else if (wa < M_SPR[24:1]) begin
                            sd_wr_addr <= SD_M_PCM + (wa - M_PCM[24:1]); sd_wr_req <= 1'b1; wst <= W_SDRAM;
                        end else if (wa < ((load_martial || load_maulers) ? MM_MAP[24:1] : M_EEP[24:1])) begin
                            sd_wr_addr <= SD_M_SPR + (wa - M_SPR[24:1]); sd_wr_req <= 1'b1; wst <= W_SDRAM;
                        end else if (load_maulers && wa < MM_CHR[24:1]) begin
                            ps_wr_addr <= PS_MAP + 23'(wa - MM_MAP[24:1]); ps0_wr_req <= 1'b1; wst <= W_PS0;
                        end else if (load_maulers && wa < MM_EEP[24:1]) begin
                            sd_wr_addr <= SD_MM_ROZ + (wa - MM_CHR[24:1]); sd_wr_req <= 1'b1; wst <= W_SDRAM;
                        end else if (wa < image_end[24:1]) begin
                            eep_we <= wbe[1]; eep_addr <= {wa[6:1], 1'b0}; eep_data <= wd[15:8]; wst <= W_EEP;
                        end else wst <= W_DROP;
                    end else if (wa < IMG_CHR[24:1]) begin        // tiles -> SDRAM
                        sd_wr_addr <= SD_TILE + (wa - IMG_TILE[24:1]); sd_wr_req <= 1'b1; wst <= W_SDRAM;
                    end else if (wa < IMG_MAP[24:1]) begin        // ROZ characters -> SDRAM, column-major within the tile
                        sd_wr_addr <= SD_ROZ + {4'd0, wchr[19:6], wchr[1:0], wchr[5:2]}; sd_wr_req <= 1'b1; wst <= W_SDRAM;
                    end else if (wa < IMG_PCM[24:1]) begin        // ROZ map -> CRAM0
                        ps_wr_addr <= PS_MAP + 23'(wa - IMG_MAP[24:1]); ps0_wr_req <= 1'b1; wst <= W_PS0;
                    end else if (wa < IMG_SPR[24:1]) begin        // PCM -> SDRAM
                        sd_wr_addr <= SD_PCM + (wa - IMG_PCM[24:1]); sd_wr_req <= 1'b1; wst <= W_SDRAM;
                    end else if (wa < IMG_EEP[24:1]) begin        // sprites -> SDRAM
                        sd_wr_addr <= SD_SPR + (wa - IMG_SPR[24:1]); sd_wr_req <= 1'b1; wst <= W_SDRAM;
                    end else if (wa < IMG_END[24:1]) begin        // EEPROM default -> the core, a byte at a time
                        eep_we <= wbe[1]; eep_addr <= {wa[6:1], 1'b0}; eep_data <= wd[15:8];
                        wst <= W_EEP;
                    end else wst <= W_DROP;
                end
                W_EEP: begin
                    eep_we <= wbe[0]; eep_addr <= {wa[6:1], 1'b1}; eep_data <= wd[7:0];
                    wst <= W_IDLE;
                end
                W_DROP: wst <= W_IDLE;
                // The SDRAM acknowledges completion. A PSRAM port acknowledges acceptance.
                W_SDRAM: if (sd_wr_ack)  begin sd_wr_req  <= 1'b0; wst <= W_IDLE; end
                W_PS0:   if (ps0_wr_ack) begin ps0_wr_req <= 1'b0; wst <= W_IDLE; end
                W_PS1:   if (ps1_wr_ack) begin ps1_wr_req <= 1'b0; wst <= W_IDLE; end
                default: wst <= W_IDLE;
            endcase
        end
    end

    // Local profile for runtime clients/packing only. Download decoding above
    // retains the original early-prefix timing; no load byte is delayed.
    (* preserve, dont_merge *) logic render_mystic, render_violent,render_metam;
    always_ff @(posedge clk) begin render_mystic <= mystic || martial || maulers; render_violent<=violent||metam;render_metam<=metam;end
    // --------------------------------------------------------------- SDRAM
    logic [24:1] c_addr  [6];
    logic        c_req   [6];
    logic        c_we    [6];
    logic [15:0] c_wdata [6];
    logic  [1:0] c_be    [6];
    logic        c_ack   [6];
    logic [15:0] sd_rdata;
    logic [24:1] b_addr;
    logic  [9:0] b_len, b_idx;
    logic        b_req, b_wr, b_done, b_abort;
    logic [15:0] b_data;
    logic  [9:0] b_widx;

    // the memory test drives the ports while it runs (the core is in reset)
    logic t_lvc_req;logic[14:0]t_lvc_addr;
    logic        t_prog_req, t_snd_req, t_tile_req, t_blk_req, t_map_req, t_pcm_req, t_spr_req;
    logic [22:1] t_prog_addr; logic [17:0] t_snd_addr; logic [19:0] t_tile_addr; logic [15:0] t_blk_addr;
    logic [19:0] t_map_addr;  logic [21:0] t_pcm_addr; logic [19:0] t_spr_addr;
    logic        t_vram_req, t_vram_we; logic [15:0] t_vram_addr, t_vram_wdata;
    wire lvc_req_i=test_run ? t_lvc_req : lvc_req;
    wire[14:0]lvc_addr_i=test_run ? t_lvc_addr : lvc_addr;
    wire         prog_req_i  = test_run ? t_prog_req  : prog_req;
    wire [22:1]  prog_addr_i = test_run ? t_prog_addr : prog_addr;
    wire         snd_req_i   = test_run ? t_snd_req   : snd_req;
    wire [17:0]  snd_addr_i  = test_run ? t_snd_addr  : snd_addr;
    wire         tile_req_i  = test_run ? t_tile_req  : tile_req;
    wire [19:0]  tile_addr_i = test_run ? t_tile_addr : tile_addr;
    wire         blk_req_i   = test_run ? t_blk_req   : blk_req;
    wire [15:0]  blk_addr_i  = test_run ? t_blk_addr  : blk_addr;
    wire         map_req_i   = test_run ? t_map_req   : map_req;
    wire [19:0]  map_addr_i  = test_run ? t_map_addr  : map_addr;
    wire         pcm_req_i   = test_run ? t_pcm_req   : pcm_req;
    wire [21:0]  pcm_addr_i  = test_run ? t_pcm_addr  : pcm_addr;
    wire         spr_req_i   = test_run ? t_spr_req   : spr_req;
    wire [19:0]  spr_addr_i  = test_run ? t_spr_addr  : spr_addr;
    wire         vram_req_i  = test_run ? t_vram_req  : vram_req;
    wire         vram_we_i   = test_run ? t_vram_we   : vram_we;
    wire [15:0]  vram_addr_i = test_run ? t_vram_addr : vram_addr;
    wire  [1:0]  vram_be_i   = test_run ? 2'b11       : vram_be;
    wire [15:0]  vram_wdata_i = test_run ? t_vram_wdata : vram_wdata;

    mem_test #(.SHRINK(TEST_SHRINK)) u_test (
        .clk(clk), .init(init), .martial(martial),.maulers(maulers),.mystic(render_mystic), .violent(render_violent),.metam(render_metam),.lvc_req(t_lvc_req),.lvc_addr(t_lvc_addr),.lvc_ack(lvc_ack),.lvc_q(lvc_q), .ready(ready), .start(test_start), .run(test_run), .done(test_done),
        .ok(test_ok), .stable(test_stable), .vram_ok(vram_ok), .vram_bad(vram_bad),
        .dl_we(dl_we && !dl_we_d), .dl_addr(dl_addr), .dl_data(dl_data),
        .prog_req(t_prog_req), .prog_addr(t_prog_addr), .prog_ack(prog_ack), .prog_q(prog_q),
        .snd_req(t_snd_req), .snd_addr(t_snd_addr), .snd_ack(snd_ack), .snd_q(snd_q),
        .tile_req(t_tile_req), .tile_addr(t_tile_addr), .tile_ack(tile_ack), .tile_q(tile_q), .tile_fifth(tile_fifth),
        .blk_req(t_blk_req), .blk_addr(t_blk_addr), .blk_wr(blk_wr), .blk_data(blk_data), .blk_ack(blk_ack),
        .map_req(t_map_req), .map_addr(t_map_addr), .map_ack(map_ack), .map_q(map_q),
        .pcm_req(t_pcm_req), .pcm_addr(t_pcm_addr), .pcm_ack(pcm_ack), .pcm_q(pcm_q),
        .spr_req(t_spr_req), .spr_addr(t_spr_addr), .spr_ack(spr_ack), .spr_q(spr_q), .spr_fifth(spr_fifth),
        .vram_req(t_vram_req), .vram_we(t_vram_we), .vram_addr(t_vram_addr), .vram_wdata(t_vram_wdata),
        .vram_ack(vram_ack), .vram_q(vram_q)
    );

    // client 0: PCM byte reads, behind a registered stage: the request comes
    // from the K054539s through two arbiters and went straight into the
    // SDRAM controller's arbitration (0.45 ns hot, missed cold). The stage
    // acks only a request still standing with the same address.
    typedef enum logic [1:0] { Q_IDLE, Q_BUSY, Q_ACK } qst_t;
    qst_t        qst;
    logic [21:0] pcm_addr_l;
    logic [15:0] pcm_word;
    always_ff @(posedge clk) begin
        pcm_ack <= 1'b0;
        if (init) begin qst <= Q_IDLE; c_req[0] <= 1'b0; end
        else case (qst)
            Q_IDLE: if (pcm_req_i && !pcm_ack) begin
                pcm_addr_l <= pcm_addr_i;
                c_addr[0] <= render_violent ? {3'b001,pcm_addr_i[21:1]} :
                    render_mystic ? SD_M_PCM + 24'(pcm_addr_i[21:1]) : SD_PCM + 24'(pcm_addr_i[21:1]);
                c_req[0] <= 1'b1; qst <= Q_BUSY;
            end
            Q_BUSY: if (c_ack[0]) begin pcm_word <= sd_rdata; c_req[0] <= 1'b0; qst <= Q_ACK; end
            Q_ACK: begin
                if (pcm_req_i && pcm_addr_i == pcm_addr_l) pcm_ack <= 1'b1;
                qst <= Q_IDLE;
            end
            default: qst <= Q_IDLE;
        endcase
    end
    assign c_we[0]   = 1'b0; assign c_wdata[0] = '0; assign c_be[0] = 2'b11;
    assign pcm_q     = pcm_addr_l[0] ? pcm_word[7:0] : pcm_word[15:8];
    // client 1: the loader
    assign c_addr[1] = sd_wr_addr;
    assign c_req[1]  = sd_wr_req;
    assign c_we[1]   = 1'b1; assign c_wdata[1] = wd; assign c_be[1] = wbe;
    assign sd_wr_ack = c_ack[1];
    // clients 2-5: none
    genvar gi;
    generate for (gi = 2; gi < 6; gi = gi + 1) begin : g_nocli
        assign c_addr[gi] = '0; assign c_req[gi] = 1'b0; assign c_we[gi] = 1'b0; assign c_wdata[gi] = '0; assign c_be[gi] = 2'b00;
    end endgenerate

    // burst port: tiles (2 words) first, then sprites (4 words), then the ROZ
    // character blocks (16 words, streamed to the client as they arrive)
    typedef enum logic [2:0] { B_IDLE, B_RUN, B_ACK, B_PICK, B_PREP } bst_t;
    bst_t  bst;
    logic[14:0]lvc_addr_l;logic lvc_continuous;logic[1:0]road_rr;
    // One complete request snapshot separates the external row-cache/test
    // mux from arbitration. Existing tags hold its payload; the following
    // prepare stage separates arbitration from physical address arithmetic.
    logic [3:0] pending_req, descriptor_live;
    logic spr_cancel_d;
    logic spr_early_ack;
    // Admission clears the delayed cancellation. During a transaction the
    // effective sticky live bit is D&&!cancel_d: its recurrence is exactly
    // E_next=E&&current_live. Only the B_ACK sprite consumer uses this bit.
    always_ff @(posedge clk) begin
        if(init || bst==B_IDLE)spr_cancel_d<=1'b0;
        else spr_cancel_d<=!spr_req_i || spr_addr_i!=spr_addr_l;
    end
    (* keep *) wire sprite_descriptor_live=descriptor_live[1] && !spr_cancel_d;
    wire sprite_can_ack = sprite_descriptor_live && spr_req_i && spr_addr_i==spr_addr_l;
    logic pending_starved,pending_quiet,pending_resume;
    logic grant_tile,grant_spr,grant_lvc;
    always_comb begin
        grant_tile=0;grant_spr=0;grant_lvc=0;
        case(road_rr)
            2'd0:begin
                if(pending_req[0])grant_tile=1;
                else if(pending_req[1])grant_spr=1;
                else if(pending_req[3])grant_lvc=1;
            end
            2'd1:begin
                if(pending_req[1])grant_spr=1;
                else if(pending_req[3])grant_lvc=1;
                else if(pending_req[0])grant_tile=1;
            end
            default:begin
                if(pending_req[3])grant_lvc=1;
                else if(pending_req[0])grant_tile=1;
                else if(pending_req[1])grant_spr=1;
            end
        endcase
    end
    logic  [1:0] bsel;                  // 0 tiles, 1 sprites, 2 ROZ blocks
    logic [19:0] tile_addr_l;
    logic [19:0] spr_addr_l;
    logic [15:0] blk_addr_l;
    logic [15:0] blk_addr_part;       // identity of a suspended, not active, block
    logic [15:0] bw [5];
    wire [21:0] tile_byte_offset = {2'd0,tile_addr_l} + {tile_addr_l,2'b00};
    // Mystic uses five words per sprite group. Fold its constant base into a
    // three-operand carry-save sum, avoiding a second carry chain after 5*x.
    wire [23:0] spr_x1={4'd0,spr_addr_l}, spr_x4={2'd0,spr_addr_l,2'b00};
    wire [23:0] spr_saved_sum=spr_x1^spr_x4^SD_M_SPR;
    wire [23:0] spr_saved_carry=((spr_x1&spr_x4)|(spr_x1&SD_M_SPR)|(spr_x4&SD_M_SPR))<<1;
    wire [23:0] mystic_spr_address=spr_saved_sum+spr_saved_carry;
    // A ROZ tile fetch (64 words, ~140 clocks) yields to the tilemap's and the
    // sprite renderer's fetches, which have a line to finish while the ROZ
    // plane runs lines ahead: a pending request of theirs aborts the burst
    // within a few clocks, and the fetch resumes from the word it reached
    // once the port has been quiet for QUIET clocks -- so it never thrashes
    // against the tilemap's back-to-back requests, whose gaps are shorter.
    // It cannot starve either, but how hard it pushes depends on how many
    // lines its renderer has in hand: with 4 or more it only takes the port
    // when free; with 2-3, after STARVE clocks without progress it takes a
    // FORCED-word chunk that is not aborted (~45 clocks, once per STARVE at
    // worst, for the others); down to one line or late, a 2xFORCED chunk
    // after STARVE/1.5 (the emblem zooming in at 3.5x needs 18 tiles a line
    // against the tilemap's four layers). A cut fetch is resumed only for a request that
    // has stood since the cut: a withdrawn one (a renderer abandoning its
    // line, the CPU's read-back moving on) starts over, so no later requester
    // of the same tile gets only its tail.
    localparam int QUIET = 24, STARVE = 192, FORCED = 16;
    wire         urgent   = roz_lead <= 4'd1;
    wire   [6:0] flen     = urgent ? 7'(2 * FORCED) : 7'(FORCED);
    logic  [6:0] blk_n;                 // words of the tile fetch delivered so far (0..64)
    logic  [5:0] blk_base;              // their index offset for the burst in progress
    logic        blk_part;              // the fetch was cut short: blk_n words are in
    // Store the last QUIET idle samples. Their AND is the same idle-run
    // threshold. Only the first FF sees the late live-request signal;
    // the reduction is driven by FFs. Keep the original no-reset policy.
    logic [QUIET-1:0] quiet_history;
    logic  [7:0] blk_wait;              // clocks the ROZ request has stood without being served
    logic        forced;
    (* keep *) wire others_render=(tile_req && !tile_ack)||(spr_req && !spr_ack);
    (* keep *) wire others_test=(t_tile_req && !tile_ack)||(t_spr_req && !spr_ack);
    wire others=test_run ? others_test : others_render;
    wire         roz_running = (bst == B_RUN) && (bsel == 2'd2);
    // registered: the renderers' requests would otherwise reach the SDRAM
    // address and command pins' IO-cell registers through the controller's
    // burst branch in one cycle (-0.08 ns); a clock later is nothing
    always_ff @(posedge clk) begin
        // synthesis translate_off
        if (!init && roz_running)
            assert (!tile_ack && !spr_ack)
                else $fatal(1,"ROZ priority-yield assumes both client ACKs are clear in B_RUN");
        // synthesis translate_on
        // In B_RUN both client ACKs are already clear: ACKs can rise only
        // in B_ACK, followed by B_IDLE/B_PICK/B_PREP before the next run.
        // Remove their redundant qualification only from ROZ priority yield;
        // keep `others` for quiet arbitration and every live-descriptor fence.
        b_abort  <= roz_running && (tile_req_i || spr_req_i) && !forced;
        quiet_history <= {quiet_history[QUIET-2:0],!others};
        blk_wait <= (!blk_req_i || blk_ack || roz_running) ? 8'd0 : (blk_wait == 8'd255 ? 8'd255 : blk_wait + 8'd1);
    end
    wire         starved = (roz_lead <= 4'd3) && (blk_wait >= (urgent ? 8'(STARVE * 2 / 3) : 8'(STARVE)));
    wire   [6:0] blk_n_now = blk_n + 7'((b_wr && bsel == 2'd2) ? 1 : 0);   // with this clock's word
    always_ff @(posedge clk) begin
        blk_wr <= 1'b0;
        if (init) begin pending_req<='0;descriptor_live<='0;lvc_ack<=0;lvc_continuous<=0;road_rr<=0;bst <= B_IDLE; b_req <= 1'b0; tile_ack <= 1'b0; spr_ack <= 1'b0; spr_early_ack <= 1'b0; blk_ack <= 1'b0; blk_part <= 1'b0; blk_n <= '0; forced <= 1'b0; end
        else begin
            tile_ack <= 1'b0; spr_ack <= 1'b0; blk_ack <= 1'b0;lvc_ack<=0;
            if(bst!=B_IDLE) begin
                if(!tile_req_i || tile_addr_i!=tile_addr_l)descriptor_live[0]<=0;
                if(spr_cancel_d)descriptor_live[1]<=0;
                if(!blk_req_i || blk_addr_i!=blk_addr_l)descriptor_live[2]<=0;
                if(!metam || !lvc_req_i || lvc_addr_i!=lvc_addr_l)begin descriptor_live[3]<=0;lvc_continuous<=0;end
            end
            if (!blk_req_i) blk_part <= 1'b0;
            case (bst)
                B_IDLE: begin
                    spr_early_ack <= 1'b0;
                    tile_addr_l<=tile_addr_i;spr_addr_l<=spr_addr_i;lvc_addr_l<=lvc_addr_i;
                    blk_addr_l <= blk_addr_i;
                    pending_req<={metam && lvc_req_i && !lvc_ack,blk_req_i && !blk_ack,
                                  spr_req_i && !spr_ack,tile_req_i && !tile_ack};
                    descriptor_live<={metam && lvc_req_i && !lvc_ack,blk_req_i && !blk_ack,
                                      spr_req_i && !spr_ack,tile_req_i && !tile_ack};
                    pending_starved<=starved;pending_quiet<=&quiet_history;
                    pending_resume<=blk_part && blk_addr_i==blk_addr_part;
                    // Use the same sampled priority as B_PICK. Address
                    // arithmetic still consumes the descriptor at B_PREP.
                    if (maulers && !test_run && spr_req && !spr_ack &&
                        !(tile_req && !tile_ack) && !(blk_req && !blk_ack && starved)) begin
                        bsel<=2'd1;
                        bst<=B_PREP;
                    end else bst<=B_PICK;
                end
                B_PICK: begin
                    if (!metam && pending_req[2] && pending_starved) begin
                        bsel <= 2'd2; forced <= 1'b1;
                        bst<=B_PREP;
                    end else if(pending_req[0] && (!metam || grant_tile))begin
                        bsel<=2'd0;if(metam)road_rr<=1;bst<=B_PREP;
                    end else if(pending_req[1] && (!metam || grant_spr))begin
                        bsel<=2'd1;if(metam)road_rr<=2;bst<=B_PREP;
                    end else if(metam && grant_lvc)begin
                        bsel<=2'd3;lvc_continuous<=descriptor_live[3];road_rr<=0;bst<=B_PREP;
                    end else if(!metam && pending_req[2] && pending_quiet)begin
                        bsel<=2'd2;forced<=0;bst<=B_PREP;
                    end else bst<=B_IDLE;
                end
                B_PREP: begin
                    case(bsel)
                    2'd0:begin
                        b_addr<=render_mystic ? 24'(tile_byte_offset>>1) : SD_TILE+{3'd0,tile_addr_l,1'b0};
                        b_len<=render_mystic ? 10'd3 : 10'd2;
                    end
                    2'd1:begin
                        b_addr <= render_mystic ? mystic_spr_address :
                            render_violent ? {2'b01,spr_addr_l,2'b00} : SD_SPR + {2'd0,spr_addr_l,2'b00};
                        b_len<=render_mystic ? 10'd5 : 10'd4;
                    end
                    2'd3:begin b_addr<={7'b1000000,lvc_addr_l,2'b00};b_len<=10'd4;end
                    default:begin
                        if (pending_resume) begin
                            blk_base <= blk_n[5:0];
                            b_addr <= {maulers ? 4'h9 : 4'h7,blk_addr_l[13:0],blk_n[5:0]};
                            b_len<=forced && blk_n<7'd64-flen ? 10'(flen) : 10'd64-10'(blk_n);
                        end else begin
                            blk_base <= '0; blk_n <= '0;
                            b_addr <= {maulers ? 4'h9 : SD_ROZ[24:21],blk_addr_l[13:0],6'd0};b_len<=forced ? 10'(flen) : 10'd64;
                        end
                        blk_part<=0;
                    end
                    endcase
                    b_req<=1;bst<=B_RUN;
                end
                B_RUN: begin
                    if (b_wr) begin
                        if (!render_mystic) bw[{1'b0,b_idx[1:0]}] <= b_data;
                        else if (bsel != 2'd2 && b_idx < 10'd5) bw[b_idx[2:0]] <= b_data;
                        // The five-word Maulers row and its ACK become visible
                        // together. The SDRAM burst still retires at b_done.
                        if (maulers && !test_run && bsel==2'd1 && b_idx==10'd4 && sprite_can_ack) begin
                            spr_ack <= 1'b1;
                            spr_early_ack <= 1'b1;
                        end
                        if (bsel == 2'd2) begin blk_wr <= 1'b1; blk_idx <= blk_base + b_idx[5:0]; blk_data <= b_data; blk_n <= blk_n + 7'd1; end
                    end
                    if (b_done) begin
                        b_req <= 1'b0;
                        // a tile fetch cut short (or a forced chunk) is resumed later, without an ack
                        forced <= 1'b0;
                        if (bsel == 2'd2 && blk_n_now != 7'd64 && descriptor_live[2] && blk_req_i && blk_addr_i==blk_addr_l) begin blk_part <= 1'b1; blk_addr_part <= blk_addr_l; bst <= B_IDLE; end
                        // An early sprite ACK has already retired this client.
                        // Keep the controller's b_done fence for ownership.
                        else if (bsel == 2'd1 && spr_early_ack) bst <= B_IDLE;
                        else bst <= B_ACK;
                    end
                end
                B_ACK: begin
                    // ack only the request that is still standing
                    if (bsel == 2'd0 && descriptor_live[0] && tile_req_i && tile_addr_i == tile_addr_l) tile_ack <= 1'b1;
                    if (bsel == 2'd1 && !spr_early_ack && sprite_can_ack) spr_ack <= 1'b1;
                    if (bsel == 2'd2 && descriptor_live[2] && blk_req_i  && blk_addr_i  == blk_addr_l)  blk_ack  <= 1'b1;
                    if(bsel==2'd3 && descriptor_live[3] && metam && lvc_continuous && lvc_req_i && lvc_addr_i==lvc_addr_l)lvc_ack<=1;
                    bst <= B_IDLE;
                end
                default: bst <= B_IDLE;
            endcase
        end
    end
    assign tile_q = (render_mystic && tile_addr_l[0]) ? {bw[0][7:0],bw[1],bw[2][15:8]} : {bw[0],bw[1]};
    assign tile_fifth = render_mystic ? (tile_addr_l[0] ? bw[2][7:0] : bw[2][15:8]) : 8'd0;
    assign spr_fifth = render_mystic ? bw[4] : 16'd0;
    assign spr_q  = {bw[0], bw[1], bw[2], bw[3]};
    assign lvc_q={bw[0],bw[1],bw[2],bw[3]};

    logic dram_cs_n_unused;
    sdram_ctrl #(.NCLI(6)) u_sdram (
        .clk(clk), .clk_pin(clk_sdram), .init(init), .rd_late(rd_late), .burst_slow(burst_slow), .ready(ready),
        .SDRAM_DQ(dram_dq), .SDRAM_A(dram_a), .SDRAM_DQML(dram_dqm[0]), .SDRAM_DQMH(dram_dqm[1]), .SDRAM_BA(dram_ba),
        .SDRAM_nCS(dram_cs_n_unused), .SDRAM_nWE(dram_we_n), .SDRAM_nRAS(dram_ras_n), .SDRAM_nCAS(dram_cas_n),
        .SDRAM_CKE(dram_cke), .SDRAM_CLK(dram_clk),
        .c_addr(c_addr), .c_req(c_req), .c_we(c_we), .c_wdata(c_wdata), .c_be(c_be), .c_ack(c_ack), .rdata(sd_rdata),
        .b_dense(maulers && !test_run && bsel==2'd1), .b_addr(b_addr), .b_len(b_len), .b_req(b_req), .b_abort(b_abort), .b_wr(b_wr), .b_idx(b_idx), .b_data(b_data), .b_done(b_done),
        .b_we(1'b0), .b_wdata(16'd0), .b_be(2'b00), .b_widx(b_widx)
    );

    // --------------------------------------------------------------- PSRAM
    // CRAM0: the ROZ map (reader 0; the characters moved to the SDRAM)
    logic        cram0_r1_ack; logic [15:0] cram0_r1_q;
    wire road_r_req,road_r_ack,road_w_req,road_w_accept,road_w_commit;
    wire[22:0]road_r_addr,road_w_addr;wire[15:0]road_r_q,road_w_data;wire[1:0]road_w_be;
    wire ps0_r_ack,ps0_w_ack,ps0_w_commit;wire[15:0]ps0_r_q;
    pregx_road_psram_bridge road_bridge(.clk(clk),.reset(init || !metam),
        .req(road_req),.we(road_we),.addr(road_addr),.be(road_be),.wdata(road_wdata),.ack(road_ack),.q(road_q),
        .r_req(road_r_req),.r_addr(road_r_addr),.r_ack(road_r_ack),.r_q(road_r_q),
        .w_req(road_w_req),.w_addr(road_w_addr),.w_be(road_w_be),.w_data(road_w_data),.w_accept(road_w_accept),.w_commit(road_w_commit));
    assign map_ack=!metam && ps0_r_ack;assign map_q=ps0_r_q;
    assign road_r_ack=metam && ps0_r_ack;assign road_r_q=ps0_r_q;
    assign road_w_accept=metam && ps0_w_ack;assign road_w_commit=metam && ps0_w_commit;
    assign ps0_wr_ack=!metam && ps0_w_ack;
    psram_port u_cram0 (
        .clk(clk), .reset(init), .slow(ps_slow),
        .r0_req(metam ? road_r_req : map_req_i), .r0_addr(metam ? road_r_addr : PS_MAP + 23'(map_addr_i[19:1])), .r0_ack(ps0_r_ack), .r0_q(ps0_r_q),
        .r1_req(1'b0), .r1_addr(23'd0), .r1_ack(cram0_r1_ack), .r1_q(cram0_r1_q),
        .w_req(metam ? road_w_req : ps0_wr_req), .w_addr(metam ? road_w_addr : ps_wr_addr), .w_data(metam ? road_w_data : wd), .w_be(metam ? road_w_be : wbe), .w_ack(ps0_w_ack), .w_commit(ps0_w_commit),
        .cram_a(cram0_a), .cram_dq(cram0_dq), .cram_wait(cram0_wait), .cram_clk(cram0_clk), .cram_adv_n(cram0_adv_n),
        .cram_cre(cram0_cre), .cram_ce0_n(cram0_ce0_n), .cram_ce1_n(cram0_ce1_n), .cram_oe_n(cram0_oe_n),
        .cram_we_n(cram0_we_n), .cram_ub_n(cram0_ub_n), .cram_lb_n(cram0_lb_n)
    );
    // CRAM1: 68000 program (reader 0) and Z80 program (reader 1, one byte of the word)
    logic [15:0] snd_word;
    logic        snd_lo;
    always_ff @(posedge clk) snd_lo <= snd_addr_i[0];
    psram_port u_cram1 (
        .clk(clk), .reset(init), .slow(ps_slow),
        .r0_req(prog_req_i), .r0_addr(PS_PROG + 23'(prog_addr_i[22:1])), .r0_ack(prog_ack), .r0_q(prog_q),
        .r1_req(snd_req_i),  .r1_addr(PS_SND  + 23'(snd_addr_i[17:1])),  .r1_ack(snd_ack),  .r1_q(snd_word),
        .w_req(ps1_wr_req), .w_addr(ps_wr_addr), .w_data(wd), .w_be(wbe), .w_ack(ps1_wr_ack), .w_commit(),
        .cram_a(cram1_a), .cram_dq(cram1_dq), .cram_wait(cram1_wait), .cram_clk(cram1_clk), .cram_adv_n(cram1_adv_n),
        .cram_cre(cram1_cre), .cram_ce0_n(cram1_ce0_n), .cram_ce1_n(cram1_ce1_n), .cram_oe_n(cram1_oe_n),
        .cram_we_n(cram1_we_n), .cram_ub_n(cram1_ub_n), .cram_lb_n(cram1_lb_n)
    );
    assign snd_q = snd_lo ? snd_word[7:0] : snd_word[15:8];

    // ---------------------------------------------------------------- SRAM
    sram_port u_sram (
        .clk(clk), .reset(init), .slow(sram_slow), .slow_wr(sram_slow_wr),
        .req(vram_req_i), .we(vram_we_i), .addr(vram_addr_i), .be(vram_be_i), .wdata(vram_wdata_i), .ack(vram_ack), .q(vram_q),
        .sram_a(sram_a), .sram_dq(sram_dq), .sram_oe_n(sram_oe_n), .sram_we_n(sram_we_n), .sram_ub_n(sram_ub_n), .sram_lb_n(sram_lb_n)
    );

    /* verilator lint_off UNUSEDSIGNAL */
    wire unused = ^{b_widx, b_idx[9:4], dram_cs_n_unused, map_addr_i[0], IMG_PROG, hd[0], cram0_r1_ack, cram0_r1_q, PS_CHR};
    /* verilator lint_on UNUSEDSIGNAL */
endmodule


//------------------------------------------------------------------------------
// One PSRAM chip (async mode, single 16-bit accesses through psram.sv) behind
// two read clients and one write client. The writer is only used while the
// image loads and has priority; its ack means "taken" (address, data and
// byte enables latched) so the loader can queue the next word while this
// one writes. The two readers alternate when both are waiting, so neither
// waits for more than one access of the other: an access is 12 clocks from
// take to ack, and both CPUs' bus cycles are 24. Reader 1 (the Z80, a byte
// of the word at a time) has a two-word cache: the word it last fetched and
// the one after it, prefetched while the chip is otherwise idle, so
// straight-line code never waits and only a jump costs an access. A read
// runs to completion even if its client withdraws; the ack is raised only
// for a request that is still standing with the same address.
//------------------------------------------------------------------------------
module psram_port (
    input  logic        clk,
    input  logic        reset,
    input  logic        slow,
    input  logic        r0_req, input  logic [22:0] r0_addr, output logic r0_ack, output logic [15:0] r0_q,
    input  logic        r1_req, input  logic [22:0] r1_addr, output logic r1_ack, output logic [15:0] r1_q,
    input  logic        w_req,  input  logic [22:0] w_addr,  input  logic [15:0] w_data, input logic [1:0] w_be,
    output logic        w_ack,
    output logic        w_commit, // later pulse: actual write completed, not queued

    output logic [21:16] cram_a,
    inout  wire  [15:0] cram_dq,
    input  logic        cram_wait,
    output logic        cram_clk, cram_adv_n, cram_cre, cram_ce0_n, cram_ce1_n, cram_oe_n, cram_we_n, cram_ub_n, cram_lb_n
);
    typedef enum logic [1:0] { P_IDLE, P_READ, P_WRITE } pst_t;
    pst_t        pst;
    logic  [1:0] who;                   // the read in flight: 0 reader 0, 1 reader 1, 2 prefetch
    logic        last;                  // the reader served last, for the alternation
    logic [22:0] addr_l;
    logic [15:0] wdata_l;
    logic  [1:0] be_l;
    logic        rd_en, wr_en, busy, avail;
    logic [15:0] dout;
    // reader 1's cache: c1 the word last fetched, c2 the word after it
    logic        c1_valid, c2_valid, pf_want;
    logic [22:0] c1_addr, c2_addr, pf_addr;
    logic [15:0] c1_q, c2_q;

    // Reader 1's request and address are taken through a register first: the
    // cache compares below then start from registers instead of the platform's
    // request mux (0.28 ns of slack at 96 MHz otherwise). The client sees its
    // ack a clock later, and drops its request a clock later still, so a
    // request being acked stays masked for two clocks.
    logic        r1_req_r, r1_ack_d;
    logic [22:0] r1_addr_r;
    always_ff @(posedge clk) begin r1_req_r <= r1_req; r1_addr_r <= r1_addr; r1_ack_d <= r1_ack; end
    // A request is still standing in the clock its ack is visible (the client
    // drops it on seeing the ack), so a request being acked is not a new one.
    wire r1_pend = r1_req_r && !r1_ack && !r1_ack_d;
    wire hit1a = r1_pend && c1_valid && (r1_addr_r == c1_addr);
    wire hit1b = r1_pend && c2_valid && (r1_addr_r == c2_addr);
    wire hit1  = hit1a || hit1b;
    wire pend0 = r0_req && !r0_ack;
    wire pend1 = r1_pend && !hit1;
    wire pick0 = pend0 && (!pend1 || last);
    wire pick1 = pend1 && !pick0;

    always_ff @(posedge clk) begin
        r0_ack <= 1'b0; r1_ack <= 1'b0; w_ack <= 1'b0; w_commit<=1'b0;
        rd_en <= 1'b0; wr_en <= 1'b0;
        if (reset) begin pst <= P_IDLE; c1_valid <= 1'b0; c2_valid <= 1'b0; pf_want <= 1'b0; last <= 1'b0; end
        else begin
            // a cache hit costs no access and is served in any state except
            // while reader 1's own fetch is in flight; moving on to the
            // prefetched word asks for the one after it
            if (hit1 && !(pst == P_READ && who == 2'd1)) begin
                r1_ack <= 1'b1; r1_q <= hit1a ? c1_q : c2_q;
                if (!hit1a) begin
                    c1_valid <= 1'b1; c1_addr <= c2_addr; c1_q <= c2_q;
                    pf_want <= 1'b1; pf_addr <= c2_addr + 23'd1;
                end
            end
            case (pst)
                P_IDLE: if (!busy && !rd_en && !wr_en) begin
                    if (w_req && !w_ack) begin
                        addr_l <= w_addr; wdata_l <= w_data; be_l <= w_be;
                        wr_en <= 1'b1; w_ack <= 1'b1; c1_valid <= 1'b0; c2_valid <= 1'b0; pf_want <= 1'b0;
                        pst <= P_WRITE;
                    end else if (pick0) begin
                        who <= 2'd0; addr_l <= r0_addr; rd_en <= 1'b1; last <= 1'b0; pst <= P_READ;
                    end else if (pick1) begin
                        who <= 2'd1; addr_l <= r1_addr_r; rd_en <= 1'b1; last <= 1'b1; pst <= P_READ;
                    end else if (pf_want) begin
                        who <= 2'd2; addr_l <= pf_addr; rd_en <= 1'b1; pf_want <= 1'b0; pst <= P_READ;
                    end
                end
                P_READ: if (avail) begin
                    case (who)
                        2'd0: if (r0_req && r0_addr == addr_l) begin r0_ack <= 1'b1; r0_q <= dout; end
                        2'd1: begin
                            if (r1_req_r && r1_addr_r == addr_l) begin r1_ack <= 1'b1; r1_q <= dout; end
                            c1_valid <= 1'b1; c1_addr <= addr_l; c1_q <= dout;
                            pf_want <= 1'b1; pf_addr <= addr_l + 23'd1;
                        end
                        default: begin c2_valid <= 1'b1; c2_addr <= addr_l; c2_q <= dout; end
                    endcase
                    pst <= P_IDLE;
                end
                P_WRITE: if (!busy && !wr_en) begin
                    w_commit<=1'b1;pst<=P_IDLE;
                end // busy rises the cycle after the issue
                default: pst <= P_IDLE;
            endcase
        end
    end

    // 96 MHz timings: the SNES core's controller with the access times padded
    // to 85 ns for the pin delays on top of the part's 70 ns: reads capture 9
    // clocks (94 ns) after the address strobe. The SNES core captures at
    // 81.5 ns (7 clocks of 85.9 MHz); 80 here would give 8 clocks (83 ns) and
    // an 11-clock access, to be tried with the memory test as the judge.
    psram #(
        .CLOCK_SPEED(96.0),
        .MAX_ACCESS_TIME_FROM_ADV(85),
        .MIN_WRITE_TIME_FROM_ADV(85)
    ) u_psram (
        .clk(clk),
        .bank_sel(addr_l[22]), .addr(addr_l[21:0]),
        .write_en(wr_en), .data_in(wdata_l), .write_high_byte(be_l[1]), .write_low_byte(be_l[0]),
        .read_en(rd_en), .slow(slow), .read_avail(avail), .data_out(dout), .busy(busy),
        .cram_a(cram_a), .cram_dq(cram_dq), .cram_wait(cram_wait), .cram_clk(cram_clk), .cram_adv_n(cram_adv_n),
        .cram_cre(cram_cre), .cram_ce0_n(cram_ce0_n), .cram_ce1_n(cram_ce1_n), .cram_oe_n(cram_oe_n),
        .cram_we_n(cram_we_n), .cram_ub_n(cram_ub_n), .cram_lb_n(cram_lb_n)
    );
endmodule


//------------------------------------------------------------------------------
// The Pocket's asynchronous SRAM (128K x 16, 10 ns) behind one request/ack
// port: the K056832 tile RAM. Every pin is a register in its IO cell
// (projects/gaia_pocket.qsf), so the pin timing is the same on every build.
// A read captures the data four clocks (42 ns) after the address, five with
// `slow`; a write holds WE low for two clocks with the data held one clock
// after, three and two with `slow_wr`. The ack goes only to a request still
// standing with the same address (a renderer withdraws at line start).
//------------------------------------------------------------------------------
module sram_port (
    input  logic        clk,
    input  logic        reset,
    input  logic        slow,           // capture one clock later
    input  logic        slow_wr,        // WE low one clock longer, data held one longer
    input  logic        req,
    input  logic        we,
    input  logic [15:0] addr,
    input  logic  [1:0] be,
    input  logic [15:0] wdata,
    output logic        ack,
    output logic [15:0] q,

    output logic [16:0] sram_a,
    inout  wire  [15:0] sram_dq,
    output logic        sram_oe_n, sram_we_n, sram_ub_n, sram_lb_n
);
    typedef enum logic [3:0] { S_IDLE, S_R1, S_R2, S_R3, S_R4, S_R5, S_RCAP, S_W0, S_W1, S_W1B, S_W2, S_W3, S_W3B, S_ACK } st_t;
    st_t         st;
    logic [15:0] addr_l, dq_out;
    logic        we_l, dq_oe;
    logic [15:0] dq_in;
    assign sram_dq = dq_oe ? dq_out : 16'bz;

    always_ff @(posedge clk) begin
        dq_in <= sram_dq;
        ack   <= 1'b0;
        if (reset) begin
            st <= S_IDLE; sram_oe_n <= 1'b1; sram_we_n <= 1'b1; sram_ub_n <= 1'b1; sram_lb_n <= 1'b1;
            dq_oe <= 1'b0; sram_a <= '0;
        end else case (st)
            S_IDLE: if (req && !ack) begin      // not the request being acked right now
                addr_l <= addr; we_l <= we;
                sram_a <= {1'b0, addr};
                if (we) begin
                    dq_out <= wdata; dq_oe <= 1'b1;
                    sram_ub_n <= ~be[1]; sram_lb_n <= ~be[0]; sram_oe_n <= 1'b1;
                    st <= S_W0;
                end else begin
                    sram_ub_n <= 1'b0; sram_lb_n <= 1'b0; sram_oe_n <= 1'b0;
                    st <= S_R1;
                end
            end
            // read: address and OE out, data back through the input register
            S_R1: st <= S_R2;
            S_R2: st <= S_R3;
            S_R3: st <= S_R4;
            S_R4: st <= slow ? S_R5 : S_RCAP;
            S_R5: st <= S_RCAP;
            S_RCAP: begin q <= dq_in; sram_oe_n <= 1'b1; sram_ub_n <= 1'b1; sram_lb_n <= 1'b1; st <= S_ACK; end
            // write: address and data settle, WE low for two cycles, data held after
            S_W0: begin sram_we_n <= 1'b0; st <= S_W1; end
            S_W1: st <= slow_wr ? S_W1B : S_W2;
            S_W1B: st <= S_W2;
            S_W2: begin sram_we_n <= 1'b1; st <= slow_wr ? S_W3B : S_W3; end
            S_W3B: st <= S_W3;
            S_W3: begin dq_oe <= 1'b0; sram_ub_n <= 1'b1; sram_lb_n <= 1'b1; st <= S_ACK; end
            S_ACK: begin
                if (req && addr == addr_l && we == we_l) ack <= 1'b1;
                st <= S_IDLE;
            end
            default: st <= S_IDLE;
        endcase
    end
endmodule


//------------------------------------------------------------------------------
// The built-in memory test. Every byte of the image is summed per region as
// it streams in; on `start` (the core held in reset) each region is read
// back through the core's own port and summed again -- twice -- so a region
// reports "ok" (read back what was loaded) and "stable" (the two passes
// agreed), which separates a wrong write from a marginal read. The tile RAM
// is then written with a pattern, read back counting bad words, and
// cleared. About 2.5 s at 96 MHz; the results sit on the diagnostic overlay.
//------------------------------------------------------------------------------
module mem_test #(
    parameter int SHRINK = 0
) (
    input  logic        clk,
    input  logic        init,
    input  logic        mystic,
    input  logic        violent,metam,martial,maulers,
    output logic lvc_req,output logic[14:0]lvc_addr,
    input logic lvc_ack,input logic[63:0]lvc_q,
    input  logic        ready,
    input  logic        start,
    output logic        run, done,
    output logic  [6:0] ok, stable,
    output logic        vram_ok,
    output logic  [3:0] vram_bad,       // bad words on a log scale: 0 none, n = 2^(n-1) .. 2^n - 1, 15 = 16384 or more
    input  logic        dl_we, input logic [24:0] dl_addr, input logic [7:0] dl_data,
    output logic        prog_req, output logic [22:1] prog_addr, input logic prog_ack, input logic [15:0] prog_q,
    output logic        snd_req,  output logic [17:0] snd_addr,  input logic snd_ack,  input logic  [7:0] snd_q,
    output logic        tile_req, output logic [19:0] tile_addr, input logic tile_ack, input logic [31:0] tile_q,
    input  logic  [7:0] tile_fifth,
    input  logic [15:0] spr_fifth,
    output logic        blk_req,  output logic [15:0] blk_addr,  input logic blk_wr,   input logic [15:0] blk_data, input logic blk_ack,
    output logic        map_req,  output logic [19:0] map_addr,  input logic map_ack,  input logic [15:0] map_q,
    output logic        pcm_req,  output logic [21:0] pcm_addr,  input logic pcm_ack,  input logic  [7:0] pcm_q,
    output logic        spr_req,  output logic [19:0] spr_addr,  input logic spr_ack,  input logic [63:0] spr_q,
    output logic        vram_req, output logic vram_we, output logic [15:0] vram_addr, output logic [15:0] vram_wdata,
    input  logic        vram_ack, input logic [15:0] vram_q
);
    // The ROM profile is stable throughout download/test. A local launch
    // register removes the global profile fanout from the test datapath;
    // identification is long settled before any profile-dependent boundary.
    (* preserve, dont_merge *) logic test_mystic, test_violent,test_metam,test_martial,test_maulers;
    always_ff @(posedge clk) begin test_mystic<=mystic;test_martial<=martial;test_violent<=violent;test_metam<=metam;test_maulers<=maulers;end
    localparam [24:0] IMG_SND  = 25'h0300000, IMG_TILE = 25'h0340000;
    localparam [24:0] IMG_CHR  = 25'h0540000, IMG_MAP  = 25'h06C0000, IMG_PCM  = 25'h0760000;
    localparam [24:0] IMG_SPR  = 25'h0B60000, IMG_EEP  = 25'h1360000;
    wire [24:0] image_snd = (test_mystic || test_violent) ? 25'h0200000 : IMG_SND;
    wire [24:0] image_tile = (test_mystic || test_violent) ? 25'h0240000 : IMG_TILE;
    wire [24:0] image_pcm = test_violent ? 25'h0640000 : test_mystic ? 25'h04C0000 : IMG_PCM;
    wire [24:0] image_spr = test_violent ? 25'h0a40000 : test_mystic ? 25'h08C0000 : IMG_SPR;
    wire [24:0] image_eep = test_maulers ? 25'h14c0000 : test_martial ? 25'h12c0000 : test_metam ? 25'h1280000 : test_violent ? 25'h1240000 : test_mystic ? 25'h0DC0000 : IMG_EEP;
    wire [24:0] image_spr_end = test_maulers ? 25'h12c0000 : test_metam ? 25'h1240000 : image_eep;
    wire [24:0] image_chr = test_maulers ? 25'h1340000 : IMG_CHR;
    wire [24:0] image_map = test_maulers ? 25'h12c0000 : IMG_MAP;
    wire has_roz = test_maulers || !(test_mystic || test_violent);
    // accesses per region, in each port's unit
    localparam [22:0] N_PROG = 23'h180000, N_SND = 23'h040000, N_TILE = 23'h080000, N_CHR = 23'h003000;   // chr: 64-word tiles
    localparam [22:0] N_MAP  = 23'h050000, N_PCM = 23'h400000, N_SPR  = 23'h100000;

    // Capture the byte and decode its region ahead of the checksum RAM.
    logic        b1_we, b1_first, b2_we, b2_first;
    logic [24:0] b1_addr;
    logic  [7:0] b1_data, b2_data;
    logic  [6:0] b2_sel;
    always_ff @(posedge clk) begin
        b1_we <= dl_we; b1_addr <= dl_addr; b1_data <= dl_data;
        b1_first <= dl_we && (dl_addr == 25'd0);
        b2_we <= b1_we; b2_data <= b1_data; b2_first <= b1_first;
        b2_sel[0] <= (b1_addr < image_snd);
        b2_sel[1] <= (b1_addr >= image_snd) && (b1_addr < image_tile);
        b2_sel[2] <= (b1_addr >= image_tile) && (b1_addr < ((test_mystic || test_violent) ? image_pcm : IMG_CHR));
        b2_sel[3] <= test_metam ? (b1_addr>=25'h1240000 && b1_addr<image_eep) :
            has_roz && b1_addr >= image_chr && b1_addr < (test_maulers ? image_eep : image_map);
        b2_sel[4] <= has_roz && b1_addr >= image_map && b1_addr < (test_maulers ? image_chr : IMG_PCM);
        b2_sel[5] <= (b1_addr >= image_pcm) && (b1_addr < image_spr);
        b2_sel[6] <= (b1_addr >= image_spr) && (b1_addr < image_spr_end);
    end

    // the read-back
    typedef enum logic [3:0] { T_IDLE, T_REQ, T_SUM, T_NEXT, T_VW, T_VR, T_VZ, T_DONE } tst_t;
    tst_t        st;
    logic  [2:0] region;
    (* preserve, dont_merge *) logic [6:0] region_onehot;
    logic        pass;
    logic [22:0] idx;
    logic [23:0] acc;
    // Use the two halves of one MLAB array for the downloaded sums and
    // first-pass sums. Valid bits clear a new image without resetting the
    // RAM. gaia_mem supplies rising-edge strobes, at least two clocks
    // apart, so a byte's update precedes the next read of the same region.
    (* ramstyle = "MLAB, no_rw_check" *) logic [23:0] checksum [16];
    wire [2:0] b2_region = { |b2_sel[6:4], b2_sel[6] || b2_sel[3] || b2_sel[2],
                             b2_sel[5] || b2_sel[3] || b2_sel[1] };
    wire sum_load = b2_first || (!init && b2_we && |b2_sel);
    logic [6:0] sum_known;
    logic load_q, sum_known_q;
    logic [2:0] load_region;
    logic [7:0] load_byte;
    logic [23:0] sum_q;
    wire first_pass_save = !init && st == T_NEXT && !pass;
    wire [3:0] sum_rd_addr = sum_load ? {1'b0, b2_region} : {pass, region};
    wire [3:0] sum_wr_addr = first_pass_save ? {1'b1, region} : {1'b0, load_region};
    wire [23:0] sum_wr_data = first_pass_save ? acc :
        (sum_known_q ? sum_q : 24'd0) + 24'(load_byte);
    always_ff @(posedge clk) begin
        sum_q <= checksum[sum_rd_addr];
        if (load_q || first_pass_save) checksum[sum_wr_addr] <= sum_wr_data;
        load_q <= sum_load;
        load_region <= b2_region;
        load_byte <= b2_data;
        sum_known_q <= !b2_first && sum_known[b2_region];
        if (init || b2_first) sum_known <= {6'd0, b2_first};
        else if (sum_load) sum_known[b2_region] <= 1'b1;
    end
    // Standard loader and memory-test arbitration keeps writeback and
    // diagnostic comparison disjoint.
    // synthesis translate_off
    always_ff @(posedge clk) begin
        if (sum_load && (!$onehot(b2_sel) || load_q))
            $fatal(1,"Invalid checksum byte region or cadence");
        if ((st == T_NEXT) && !init && (sum_load || load_q))
            $fatal(1,"Checksum test overlaps the image loader");
    end
    // synthesis translate_on
    logic        start_d;
    logic [16:0] vbad;                  // bad tile RAM words, counted in full
    logic [11:0] bytes_r;
    logic [8:0] byte_pair [5];
    logic sample_pend,add_pend;
    logic        ack;
    // Each response supplies at most ten valid bytes. Select them before
    // the shared pair adders and retain the existing two checksum stages.
    logic [79:0] readback_bytes;
    always_comb begin
        case(region)
            3'd0: readback_bytes = {64'd0,prog_q};
            3'd1: readback_bytes = {72'd0,snd_q};
            3'd2: readback_bytes = {40'd0,tile_fifth,tile_q};
            3'd3: readback_bytes = test_metam ? {16'd0,lvc_q} : {64'd0,blk_data};
            3'd4: readback_bytes = {64'd0,map_q};
            3'd5: readback_bytes = {72'd0,pcm_q};
            default: readback_bytes = {spr_fifth,spr_q};
        endcase
    end
    wire [9:0] first_four = 10'(byte_pair[0]) + 10'(byte_pair[1]);
    wire [9:0] next_four = 10'(byte_pair[2]) + 10'(byte_pair[3]);
    // The terminal limits are compile-time constants. Compare them before
    // selecting a region, so the late region decode selects only one bit,
    // rather than feeding a 23-bit subtractor and equality reduction.
    // Keep 23-bit subtraction explicit, including zero after SHRINK.
    (* keep *) wire [6:0] terminal_match;
    assign terminal_match[0] = (test_mystic || test_violent) ?
        idx==((23'h100000 >> SHRINK)-23'd1) : idx==((N_PROG >> SHRINK)-23'd1);
    assign terminal_match[1] = idx==((N_SND >> SHRINK)-23'd1);
    assign terminal_match[2] = test_violent ?
        idx==((23'h100000 >> SHRINK)-23'd1) : idx==((N_TILE >> SHRINK)-23'd1);
    assign terminal_match[3] = test_metam ?
        idx==((23'h008000 >> SHRINK)-23'd1) : idx==((N_CHR >> SHRINK)-23'd1);
    assign terminal_match[4] = test_maulers ?
        idx==((23'h040000 >> SHRINK)-23'd1) : idx==((N_MAP >> SHRINK)-23'd1);
    assign terminal_match[5] = idx==((N_PCM >> SHRINK)-23'd1);
    assign terminal_match[6] = (test_martial || test_maulers) ? idx==((23'h100000 >> SHRINK)-23'd1) :
        test_mystic ? idx==((23'h080000 >> SHRINK)-23'd1) : idx==((N_SPR >> SHRINK)-23'd1);
    logic last_hit;
    always_comb begin
        case (region)
            3'd0: begin ack=prog_ack; last_hit=terminal_match[0]; end
            3'd1: begin ack=snd_ack; last_hit=terminal_match[1]; end
            3'd2: begin ack=tile_ack; last_hit=terminal_match[2]; end
            3'd3: begin ack=test_metam ? lvc_ack : blk_ack; last_hit=terminal_match[3]; end
            3'd4: begin ack=map_ack; last_hit=terminal_match[4]; end
            3'd5: begin ack=pcm_ack; last_hit=terminal_match[5]; end
            default: begin ack=spr_ack; last_hit=terminal_match[6]; end
        endcase
    end
    assign prog_req = run && st == T_REQ && region_onehot[0];  assign prog_addr = idx[21:0];
    assign snd_req  = run && st == T_REQ && region_onehot[1];  assign snd_addr  = idx[17:0];
    assign tile_req = run && st == T_REQ && region_onehot[2];  assign tile_addr = idx[19:0];
    assign lvc_req=run && st==T_REQ && region_onehot[3] && test_metam;assign lvc_addr=idx[14:0];
    assign blk_req  = run && st == T_REQ && region_onehot[3] && has_roz;  assign blk_addr  = idx[15:0];
    assign map_req  = run && st == T_REQ && region_onehot[4] && has_roz;  assign map_addr  = {idx[18:0], 1'b0};
    assign pcm_req  = run && st == T_REQ && region_onehot[5];  assign pcm_addr  = idx[21:0];
    assign spr_req  = run && st == T_REQ && region_onehot[6];  assign spr_addr  = idx[19:0];
    // the tile RAM pattern: every address bit in both bytes
    wire [15:0] vpat = idx[15:0] ^ {idx[10:0], 5'b10110} ^ 16'hA55A;
    assign vram_req   = run && (st == T_VW || st == T_VR || st == T_VZ);
    assign vram_we    = st == T_VW || st == T_VZ;
    assign vram_addr  = idx[15:0];
    assign vram_wdata = (st == T_VZ) ? 16'd0 : vpat;

    wire absent_region=!has_roz && (region==3'd4 || (region==3'd3 && !test_metam));
    always_ff @(posedge clk) begin
        start_d <= start;
        for(int p=0; p<5; p++)
            byte_pair[p] <= 9'(readback_bytes[16*p+:8]) + 9'(readback_bytes[16*p+8+:8]);
        bytes_r <= 12'(first_four) + 12'(next_four) + 12'(byte_pair[4]);
        sample_pend<=st==T_REQ && !absent_region && ((region==3'd3 && !test_metam) ? blk_wr : ack);
        add_pend<=sample_pend;
        if(!init && (st==T_REQ || st==T_SUM) && add_pend)acc<=acc+24'(bytes_r);
        if (init) begin sample_pend<=0;add_pend<=0;st <= T_IDLE; region_onehot <= 7'd0; run <= 1'b0; done <= 1'b0; ok <= '0; stable <= '0; vram_ok <= 1'b0; vram_bad <= '0; vbad <= '0; end
        else case (st)
            T_IDLE: if (start && !start_d && ready) begin
                run <= 1'b1; done <= 1'b0; region <= 3'd0; region_onehot <= 7'b0000001; pass <= 1'b0; idx <= '0; acc <= '0; sample_pend<=0;add_pend <= 1'b0; st <= T_REQ;
            end
            T_REQ: if (absent_region) begin
                // Absent ROZ regions: leave ok/stable low, advertised by mask67.
                st <= T_SUM;
            end else begin
                if (ack) begin
                    if (last_hit) st <= T_SUM; else idx <= idx + 23'd1;
                end
            end
            // Region, pass and accumulator stay unchanged until BOTH valid
            // stages drain, including a last streamed blk_wr adjacent to ACK.
            T_SUM: if(!sample_pend && !add_pend)st<=T_NEXT;
            T_NEXT: begin
                if (!pass) ok[region] <= !absent_region && (acc == (sum_known[region] ? sum_q : 24'd0));
                else stable[region] <= !absent_region && (acc == sum_q);
                acc <= '0; idx <= '0; st <= T_REQ;
                if (region != 3'd6) begin region <= region + 3'd1; region_onehot <= region_onehot << 1; end
                else if (!pass) begin pass <= 1'b1; region <= 3'd0; region_onehot <= 7'b0000001; end
                else begin vbad <= '0; st <= T_VW; end
            end
            T_VW: if (vram_ack) begin
                if (idx[15:0] == 16'hffff) begin idx <= '0; st <= T_VR; end else idx <= idx + 23'd1;
            end
            T_VR: if (vram_ack) begin
                if (vram_q != vpat) vbad <= vbad + 17'd1;
                if (idx[15:0] == 16'hffff) begin idx <= '0; st <= T_VZ; end else idx <= idx + 23'd1;
            end
            T_VZ: if (vram_ack) begin       // leave the tile RAM clear, as the game expects
                if (idx[15:0] == 16'hffff) st <= T_DONE; else idx <= idx + 23'd1;
            end
            T_DONE: begin
                vram_ok  <= (vbad == 17'd0);
                vram_bad <= (vbad == 17'd0) ? 4'd0 : (vbad[16:14] != 3'd0) ? 4'd15 :
                            vbad[13] ? 4'd14 : vbad[12] ? 4'd13 : vbad[11] ? 4'd12 : vbad[10] ? 4'd11 : vbad[9] ? 4'd10 :
                            vbad[8] ? 4'd9 : vbad[7] ? 4'd8 : vbad[6] ? 4'd7 : vbad[5] ? 4'd6 : vbad[4] ? 4'd5 :
                            vbad[3] ? 4'd4 : vbad[2] ? 4'd3 : vbad[1] ? 4'd2 : 4'd1;
                run <= 1'b0; done <= 1'b1; st <= T_IDLE;
            end
            default: st <= T_IDLE;
        endcase
    end
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused = ^{idx[22:16]};
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
