// Orders four completed tile planes between sprite object boundaries, then
// accumulates accepted fragments in RGB. Deferred shadow objects are supplied
// last by the producer; every tile is completed before that partition starts.
// Tile read port is registered once; palette port is registered once.
`default_nettype none
module pregx_mystic_compositor (
    input logic clk, reset, line_start,
    input logic violent,metam,martial,maulers,
    input logic[10:0]road_pen,input logic road_opaque,road_ready,
    input logic roz_enable,
    input logic [1:0] last_mix,
    input logic [7:0] k55regs[48],
    input logic [15:0] k38regs[16],
    input logic [9:0] alpha1, alpha2, alpha3,
    input logic sprite_busy,
    input logic order_valid,
    input logic [7:0] order_priority,
    input logic order_deferred,
    output logic order_ready,
    input logic fragment_valid,
    output logic fragment_ready,
    input logic [8:0] fragment_x,
    input logic [11:0] fragment_pen,
    input logic [9:0] fragment_level,
    input logic fragment_shadow,
    input logic [1:0] fragment_table, fragment_condition,
    input logic [7:0] fragment_z, fragment_pri,
    output logic [8:0] tile_x,
    input logic [11:0] tile_pen[4],
    input logic [3:0] tile_opaque,
    input logic [3:0] tile_nonempty,
    input logic [1:0] tile_category[4],
    output wire [10:0] palette_addr,
    input logic [23:0] palette_q,
    input logic [8:0] scan_x,
    output wire [23:0] rgb,
    output logic busy
);
    typedef enum logic [2:0] {IDLE,CLEAR,OBJECTS,TILE_PRIME,TILE_RUN,DRAIN,SELECT_WAIT,MASK_WAIT} state_t;
    state_t state;
    // Static board width settles while reset is held. Keep profile decode
    // off the tile lookahead -> road line-address carry chain.
    (* preserve, dont_merge *) logic wide_tiles;
    always_ff @(posedge clk) wide_tiles <= violent || martial;
    logic [4:0] done_tiles, enables;
    logic sprite_enable;
    logic [7:0] priorities[5], shadow_on, mix, mix_on;
    logic [9:0] levels[4];
    logic [9:0] object_levels[4];
    logic [7:0] tile_brightness[4], object_brightness;
    function automatic [7:0] brightness_factor(input logic [1:0] selector);
        case(selector)
            2'd1: return k38regs[11][7:0];
            2'd2: return k38regs[12][15:8];
            2'd3: return k38regs[12][7:0];
            default: return 8'hff;
        endcase
    endfunction
    logic[7:0]current_brightness;
    // A tile changes the shared palette contrast even when its pixels are transparent.
    // Before the first painter pass MAME retains the last enabled tile's contrast.
    // Snapshot with the other line controls, then select the lowest priority
    // (lower tile index wins ties) in two registered levels. CLEAR/MASK_WAIT
    // already precede all accepted fragments; no painter cycle is added.
    logic [3:0] seed_enables;
    logic [1:0] seed_valid;
    logic [7:0] seed_priority[2], seed_brightness[2];
    wire[1:0]road_mix=k55regs[35][3:2];
    logic[7:0]road_control;
    always_comb case(road_mix)1:road_control=k38regs[13][7:0];2:road_control=k38regs[14][15:8];3:road_control=k38regs[14][7:0];default:road_control=0;endcase
    wire road_hide=k55regs[35]!=8'hff && road_mix!=0 && road_control[4:0]==5'd31;
    logic [9:0] roz_level;
    logic [2:0] layer;
    logic [8:0] x;
    logic have_tile;
    logic [2:0] next_tile;
    logic [7:0] next_priority;
    // Two registered comparator levels keep tile priority selection out of
    // the object-ready path. Higher layer indices paint first on a tie.
    logic [2:0] pair_valid;
    logic [2:0] pair_tile[3];
    logic [7:0] pair_priority[3];
    always_ff @(posedge clk) begin
        if(reset || line_start) begin
            pair_valid<=2'd0;have_tile<=1'b0;next_tile<=3'd0;next_priority<=8'd0;
            for(int g=0;g<3;g++) begin pair_tile[g]<=3'd0;pair_priority[g]<=8'd0;end
        end else begin
            for(int g=0;g<2;g++) begin
                if(enables[2*g+1] && !done_tiles[2*g+1] &&
                   (!(enables[2*g] && !done_tiles[2*g]) ||
                    priorities[2*g+1]>=priorities[2*g])) begin
                    pair_valid[g]<=1'b1;pair_tile[g]<=3'(2*g+1);
                    pair_priority[g]<=priorities[2*g+1];
                end else begin
                    pair_valid[g]<=enables[2*g] && !done_tiles[2*g];
                    pair_tile[g]<=3'(2*g);pair_priority[g]<=priorities[2*g];
                end
            end
            pair_valid[2]<=enables[4] && !done_tiles[4];pair_tile[2]<=3'd4;pair_priority[2]<=priorities[4];
            if(pair_valid[2] && (!pair_valid[0] || pair_priority[2]>=pair_priority[0]) &&
                (!pair_valid[1] || pair_priority[2]>=pair_priority[1]))begin
                have_tile<=1'b1;next_tile<=3'd4;next_priority<=pair_priority[2];
            end else if(pair_valid[1] && (!pair_valid[0] || pair_priority[1]>=pair_priority[0])) begin
                have_tile<=1'b1;next_tile<=pair_tile[1];next_priority<=pair_priority[1];
            end else begin
                have_tile<=pair_valid[0];next_tile<=pair_tile[0];next_priority<=pair_priority[0];
            end
        end
    end
    // Compare both priorities before the late header-ready qualifier. This
    // is the same ordering predicate, with a one-bit selection instead of
    // an eight-bit priority mux on the pixel/RAM address readiness path.
    (* keep *) wire header_before=order_deferred || next_priority>order_priority;
    (* keep *) wire early_before=early_deferred || next_priority>early_priority;
    wire paint_before = have_tile && (!sprite_busy ||
        (order_valid && header_before) ||
        (martial && early_order_live && !order_valid && early_before));
    // Only the active sprite consumes fragment_ready. During its pixel
    // state it is busy and cannot also be presenting a new order header.
    wire fragment_tile_first=martial && have_tile && early_order_live && early_before;
    logic rgb_busy, rgb_ready, sprite_rgb_ready, tile_stream_ready;
    logic finish_pending;
    logic early_prime_done, early_order_live, early_deferred;
    logic [7:0] early_priority;
    wire rgb_finish=martial && finish_pending && state==OBJECTS && !sprite_busy && !have_tile && !rgb_busy;
    wire rgb_foreground=state==TILE_RUN ? (tile_mix!=2'd0) : (!fragment_shadow && fragment_level!=10'd255);
    wire [1:0] rgb_mix=state==TILE_RUN ? tile_mix : fragment_table;
    wire [2:0] rgb_source=state==TILE_RUN ? layer : 3'd4;
    wire [7:0] source_brightness[5];
    assign source_brightness[0]=tile_brightness[0];
    assign source_brightness[1]=tile_brightness[1];
    assign source_brightness[2]=tile_brightness[2];
    assign source_brightness[3]=tile_brightness[3];
    assign source_brightness[4]=object_brightness;
    logic rgb_valid;
    logic [8:0] rgb_x;
    logic [10:0] rgb_pen;
    logic [9:0] rgb_level;
    logic [7:0] rgb_brightness;
    logic rgb_tile, rgb_shadow;
    logic [7:0] rgb_top;
    logic [1:0] rgb_table,rgb_condition;
    logic [7:0] rgb_z,rgb_pri;
    logic [1:0] mix_mask;
    wire [1:0] tile_mix = (tile_category[layer[1:0]] & ~mix_mask) |
                           (2'(mix >> {layer[1:0],1'b0}) & mix_mask);
    wire [1:0] selected_mix_mask=2'(mix_on >> {layer[1:0],1'b0});
    wire [1:0] vio_internal = 2'(mix >> {layer[1:0],1'b0}) & selected_mix_mask;
    wire [1:0] vio_external = last_mix & ~mix_mask;
    logic [9:0] vi;
    // Preserve MAME's declared tile additive approximation separately from
    // the existing Mystic RGB arithmetic. Category is a boolean in Violent.
    wire [7:0] vi8 = vi[8] ? (vi[7:0]!=8'd255 ? vi[7:0] : 8'd0) : vi[7:0];
    // M5 tile category selects K38's reference ordinary interpolation. The
    // real continue glyph is category1 in layer0; forcing layer1 misses it.
    // Frozen jlrh arithmetic is used for all four routed tile categories,
    // including layer0 whose mix signal is absent in that reference wrapper.
    function automatic logic [9:0] martial_tile_alpha(input logic [7:0] control);
        logic [4:0] inverse_level;
        logic [7:0] weight;
        inverse_level=5'd31-control[4:0];
        weight={inverse_level,inverse_level[4:2]};
        if(control[5] && weight!=8'd0) weight=~weight;
        return {2'd0,weight};
    endfunction
    // The shared chip command selects the foreground weight and arithmetic
    // mode. Keep object commands separate from the qualified tile policy.
    function automatic logic [9:0] martial_object_alpha(input logic [7:0] control);
        logic [4:0] weight;
        weight=control[5] ? control[4:0] : 5'd31-control[4:0];
        return {k38regs[15][1],control[5],weight,weight[4:2]};
    endfunction
    // Decode visibility and external fallback before selecting the payload.
    (* keep *) wire [3:0] level_visible, level_low_nonzero, level_low_not_ff;
    genvar paint_l;
    generate for(paint_l=0;paint_l<4;paint_l=paint_l+1) begin: paint_predicates
        assign level_visible[paint_l]=levels[paint_l][8] || (|levels[paint_l][7:0]);
        assign level_low_nonzero[paint_l]=|levels[paint_l][7:0];
        assign level_low_not_ff[paint_l]=levels[paint_l][7:0]!=8'hff;
    end endgenerate
    wire use_ordinary_level = martial || !(violent || metam);
    wire use_external_level = tile_category[layer[1:0]]!=2'd0 && level_low_not_ff[vio_external];
    // The ordinary and external lookups are mutually exclusive. Share their
    // weight mux while keeping the live external command on the current cycle.
    (* keep *) wire [1:0] tile_level_index = use_ordinary_level ? tile_mix : vio_external;
    wire [9:0] selected_tile_level = levels[tile_level_index];
    wire [9:0] tile_level = {selected_tile_level[9:8] & {2{use_ordinary_level}},
        (use_ordinary_level || (violent && use_external_level)) ? selected_tile_level[7:0] : vi8};
    wire vi_visible=(|vi[7:0]) && (!vi[8] || vi[7:0]!=8'hff);
    wire tile_visible=martial ? level_visible[tile_mix] :
        violent ? (use_external_level ? level_low_nonzero[vio_external] : vi_visible) :
        metam ? vi_visible : level_visible[tile_mix];
    wire tile_accept = layer==3'd4 ? road_opaque : tile_opaque[layer[1:0]] && (tile_visible || (martial && tile_mix!=2'd0));
    // Keep the synchronous tile RAM address independent of its returned
    // opaque/category data. Tile runs start with an empty RGB pipeline and
    // visit each x once, so even transparent pixels can obey ready directly.
    // Each tile run starts after !rgb_busy, visits X=0..width-1 once,
    // and drains completely before another layer/object. No in-flight X can
    // equal the next X. Keep the generic hazard comparator out of the tile
    // RAM lookahead and tile admission paths. Keep the generic check in
    // simulation to catch changes to this scheduling contract.
    wire advance_tile = tile_stream_ready;
    // synthesis translate_off
    always_ff @(posedge clk)
        if(!reset && !line_start && state==TILE_RUN && advance_tile && !rgb_ready)
            $fatal(1,"Bounded unique-X tile stream violated RGB readiness");
    always_ff @(posedge clk)
        if(!reset && !line_start && state==TILE_RUN && !advance_tile)
            $fatal(1,"Tile read-ahead requires an unstalled run");
    // synthesis translate_on
    always_comb begin
        // Reading the next x on the current accepted edge maintains a one-
        // fragment/clock stream through the real registered tile line RAM.
        tile_x=x;
        if(state==TILE_RUN && x<(wide_tiles ? 9'd383 : 9'd287)) tile_x=x+9'd1;
        rgb_valid=fragment_valid && sprite_enable && state==OBJECTS && !fragment_tile_first;
        rgb_x=fragment_x;rgb_pen=fragment_pen[10:0];rgb_level=fragment_level;
        rgb_brightness=(metam || maulers) ? current_brightness : object_brightness;
        rgb_tile=1'b0;rgb_top=fragment_pri;rgb_shadow=fragment_shadow;
        rgb_table=fragment_table;rgb_condition=fragment_condition;
        rgb_z=fragment_z;rgb_pri=fragment_pri;
        if(state==TILE_RUN) begin
            rgb_valid=tile_accept;rgb_x=x;rgb_pen=layer==3'd4 ? road_pen : tile_pen[layer[1:0]][10:0];
            rgb_level=layer==3'd4 ? (maulers ? roz_level : 10'd255) : tile_level;rgb_tile=1'b1;
            rgb_brightness=layer==3'd4 ? current_brightness : tile_brightness[layer[1:0]];
            rgb_top=shadow_on[layer] ? priorities[layer] : 8'hff;
            rgb_shadow=1'b0;rgb_table=2'd0;rgb_condition=2'd3;
            rgb_z=8'd0;rgb_pri=priorities[layer];
        end
        // Ready is consumed only with order_valid. In that domain the early
        // !order_valid term of paint_before is false. Keep valid out of its
        // own ready feedback; paint/fragment scheduling remains unchanged.
        order_ready=(martial && state==CLEAR && !early_prime_done) ||
                    (state==OBJECTS && !rgb_busy &&
                     (!have_tile || (sprite_busy && !header_before)));
        fragment_ready=state==OBJECTS && !fragment_tile_first && (!sprite_enable || sprite_rgb_ready);
        // Martial's final RAMwrite has already retired when rgb_busy
        // falls. Expose true quiescence without an extra FSM idle bubble.
        busy=state!=IDLE && !(martial && state==OBJECTS && !sprite_busy &&
                             !have_tile && !rgb_busy && !finish_pending);
    end
    logic [8:0] shadow_delta[9];
    always_comb for(int c=0;c<9;c++) shadow_delta[c]=k38regs[c+2][8:0];
    pregx_rgb_line #(.COMPOSITOR_STREAMS(1'b1)) accumulator(
        .clk(clk),.reset(reset),.violent(violent || martial),.line_start(line_start),
        .martial(martial),.finish(rgb_finish),.fragment_foreground(rgb_foreground),
        .fragment_mix(rgb_mix),.fragment_source(rgb_source),
        .mix_levels(levels),.object_levels(object_levels),.source_brightness(source_brightness),
        .backdrop({k38regs[0][7:0],k38regs[1]}),.shadow_delta(shadow_delta),.noclip(k38regs[15][5]),
        .busy(rgb_busy),.fragment_valid(rgb_valid),.fragment_ready(rgb_ready),
        .stream_ready(tile_stream_ready),
        .probe_x(fragment_x),.probe_ready(sprite_rgb_ready),
        .fragment_x(rgb_x),.fragment_pen(rgb_pen),.fragment_level(rgb_level),
        .fragment_brightness(rgb_brightness),
        .fragment_tile(rgb_tile),.fragment_toppri(rgb_top),.fragment_shadow(rgb_shadow),
        .fragment_table(rgb_table),.fragment_condition(rgb_condition),
        .fragment_z(rgb_z),.fragment_pri(rgb_pri),
        .palette_addr(palette_addr),.palette_q(palette_q),.scan_x(scan_x),.scan_rgb(rgb)
    );
    always_ff @(posedge clk) begin
        if(reset) begin state<=IDLE;done_tiles<='0;x<='0;layer<='0;finish_pending<=1'b0;early_prime_done<=1'b0;early_order_live<=1'b0;early_priority<='0;early_deferred<=1'b0;end
        else if(line_start) begin
            state<=CLEAR;done_tiles<='0;x<='0;finish_pending<=martial;early_prime_done<=1'b0;early_order_live<=1'b0;
            enables<={(metam || (maulers && roz_enable)) && k55regs[45][5] && !road_hide,k55regs[45][3:0]} & {5{k38regs[15][0]}};
            sprite_enable<=k55regs[45][4] && k38regs[15][0];
            priorities[0]<=k55regs[7];priorities[1]<=k55regs[10];
            priorities[2]<=k55regs[13];priorities[3]<=k55regs[14];priorities[4]<=k55regs[16];
            seed_enables<=k55regs[45][3:0];
            shadow_on<=k55regs[40];mix<=k55regs[33];mix_on<=k55regs[34];
            levels[0]<=10'd255;
            object_levels[0]<=10'd255;
            object_levels[1]<=martial_object_alpha(k38regs[13][7:0]);
            object_levels[2]<=martial_object_alpha(k38regs[14][15:8]);
            object_levels[3]<=martial_object_alpha(k38regs[14][7:0]);
            levels[1]<=martial ? martial_tile_alpha(k38regs[13][7:0]) : alpha1;
            levels[2]<=martial ? martial_tile_alpha(k38regs[14][15:8]) : alpha2;
            levels[3]<=martial ? martial_tile_alpha(k38regs[14][7:0]) : alpha3;
            roz_level<=k55regs[35]==8'hff ? 10'd255 : martial_tile_alpha(road_control);
            for(int l=0;l<4;l++)
                tile_brightness[l]<=brightness_factor(k55regs[42][2*l+:2]);
            object_brightness<=brightness_factor(k55regs[44][0] ? k55regs[43][1:0] : 2'd0);
        end else begin
            if(rgb_finish)finish_pending<=1'b0;
            if(martial && state==CLEAR && !early_prime_done && order_valid)begin
                early_prime_done<=1'b1;early_order_live<=1'b1;
                early_priority<=order_priority;early_deferred<=order_deferred;
            end
            if(state==OBJECTS && order_valid)early_order_live<=1'b0;
            case(state)
            // Tile bank swaps after line_start. Sample the completed scan-bank
            // summary after RGB clear, then settle both selector registers.
            CLEAR: begin
                for(int g=0;g<2;g++) begin
                    seed_valid[g]<=seed_enables[2*g] || seed_enables[2*g+1];
                    if(seed_enables[2*g+1] &&
                       (!seed_enables[2*g] || priorities[2*g+1]<priorities[2*g])) begin
                        seed_priority[g]<=priorities[2*g+1];
                        seed_brightness[g]<=tile_brightness[2*g+1];
                    end else begin
                        seed_priority[g]<=priorities[2*g];
                        seed_brightness[g]<=tile_brightness[2*g];
                    end
                end
                if(!rgb_busy) begin enables<=enables & (metam ? 5'h1f : {maulers,tile_nonempty});state<=MASK_WAIT;end
            end
            MASK_WAIT: begin
                if(seed_valid[1] && (!seed_valid[0] || seed_priority[1]<seed_priority[0]))
                    current_brightness<=seed_brightness[1];
                else current_brightness<=seed_valid[0] ? seed_brightness[0] : 8'hff;
                state<=SELECT_WAIT;
            end
            OBJECTS: begin
                layer<=next_tile;
                x<='0;
                if(paint_before && !rgb_busy && (next_tile!=3'd4 || road_ready)) state<=TILE_PRIME;
                else if(!sprite_busy && !have_tile && !rgb_busy && !finish_pending) state<=IDLE;
            end
            TILE_PRIME: begin
                state<=TILE_RUN;
                mix_mask<=selected_mix_mask;
                vi<=levels[vio_internal];
                if(layer!=3'd4)current_brightness<=tile_brightness[layer[1:0]];
            end
            TILE_RUN: if(advance_tile) begin
                if(x==(wide_tiles ? 9'd383 : 9'd287)) begin done_tiles[layer]<=1'b1;state<=DRAIN;end
                else x<=x+9'd1;
            end
            // Even a fully transparent tile may drain immediately. Allow the
            // updated done mask through both selector registers before ready.
            DRAIN: if(!rgb_busy) state<=SELECT_WAIT;
            SELECT_WAIT: state<=OBJECTS;
            default: state<=IDLE;
        endcase
        end
    end
    // Logical palette has11address bits; raw palette bit11 is outside the
    // actual2048-entry RAM, preserved at the producer for its own diagnostics.
    wire unused_palette_bit = ^{fragment_pen[11],tile_pen[0][11],tile_pen[1][11],tile_pen[2][11],tile_pen[3][11]};
endmodule
`default_nettype wire
