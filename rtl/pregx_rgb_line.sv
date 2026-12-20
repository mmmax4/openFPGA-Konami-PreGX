// Ordered Mystic RGB line accumulator. The caller supplies fragments in global
// sprite/tile order and performs sprite solid-Z/pen acceptance before admission.
// Palette read is one registered clock, as on gaia_main's scanout port.
// Same-address requests wait until older writes retire; distinct pixels sustain
// one fragment/clock. Producer order and machine wiring are qualified separately.
`default_nettype none
module pregx_rgb_line #(
    parameter int WIDTH = 288,
    parameter int AW = 9,
    parameter bit COMPOSITOR_STREAMS = 1'b0
) (
    input logic clk, reset,
    input logic violent,
    // Martial retains one foreground candidate separately from opaque RGB.
    input logic martial, finish,
    input logic fragment_foreground,
    input logic [1:0] fragment_mix,
    input logic [2:0] fragment_source,
    input logic [9:0] mix_levels[4],
    input logic [9:0] object_levels[4],
    input logic [7:0] source_brightness[5],
    input logic line_start,
    input logic [23:0] backdrop,
    input logic [8:0] shadow_delta [9],
    input logic noclip,
    output logic busy,
    input logic fragment_valid,
    output logic fragment_ready,
    // Readiness for an externally proven bounded, unique-X tile stream.
    // The ordinary admission interface below still enforces all hazards.
    output wire stream_ready,
    input logic [AW-1:0] fragment_x,
    // Read-only admission probe: keeps a producer ready path before its X mux.
    input logic [AW-1:0] probe_x,
    output logic probe_ready,
    input logic [10:0] fragment_pen,
    input logic [9:0] fragment_level,
    input logic [7:0] fragment_brightness,
    input logic fragment_tile,
    input logic [7:0] fragment_toppri,
    input logic fragment_shadow,
    input logic [1:0] fragment_table,
    input logic [1:0] fragment_condition,
    input logic [7:0] fragment_z, fragment_pri,
    output wire [10:0] palette_addr,
    input logic [23:0] palette_q,
    input logic [AW-1:0] scan_x,
    output logic [23:0] scan_rgb
);
    localparam int DEPTH = 1 << AW;
    logic bank, clearing, initialized;
    // Raw reset still cancels every state/RAM write on its original edge.
    // A ready output under raw reset cannot transfer work; initialized and
    // line clearing mask the delayed qualifier when normal operation resumes.
    (* preserve, dont_merge *) logic admission_reset = 1'b1;
    always_ff @(posedge clk) admission_reset <= reset;
    logic [AW-1:0] clear_x;
    logic [23:0] line_backdrop;
    logic [8:0] line_delta[9];
    logic line_noclip;
    // Explicit banks avoid a flattened three-address (RMW read/write plus
    // scanout) RAM. Each physical bank needs one read and one write port;
    // scanout reads the bank opposite the current render/RMW bank.
    // Width40 uses the unused width of the same two M10Ks per bank.
    // Martial high bits: {unused2, FGvalid, FGmix2, FGpen11}.
    logic [39:0] colors0[DEPTH],colors1[DEPTH];
    logic [39:0] color0_q,color1_q;
    logic read_bank,scan_active;
    // Only the current render line needs topmost and shadow Z/priority state.
    // Legacy low24 retain {topmost,shadowZ,shadowPriority} exactly.
    // Martial: {unused,FGsource3,FGpri8,BGsource3,BGshadowEnable,
    //           BGpri8,shadowZ8,shadowPriority8}. Same two M10Ks at width40.
    logic [39:0] state_ram[DEPTH];
    wire [39:0] color_q=read_bank ? color1_q : color0_q;
    wire [23:0] dst_q=color_q[23:0];
    logic [39:0] state_q;
    assign scan_rgb=scan_active ? (read_bank ? color0_q[23:0] : color1_q[23:0]) : 24'd0;
    logic [3:0] pending;
    logic [AW-1:0] addresses[4];
    logic [39:0] state_pipe[1:3];
    logic [15:0] meta_pipe[1:3];
    logic foreground0, resolve0;
    logic [1:0] mix0;
    logic [2:0] source0;
    logic [10:0] pen0;
    logic resolving, have_foreground;
    logic [AW-1:0] foreground_min, foreground_max, resolve_x, resolve_next_x;
    typedef enum logic [1:0] {RP_PRIME,RP_FEED,RP_DRAIN} resolve_state_t;
    resolve_state_t resolve_state;
    wire resolve_issue=resolving && resolve_state==RP_FEED;
    wire [AW-1:0] read_x=resolving ?
        ((resolve_issue && resolve_x<foreground_max) ? resolve_next_x : resolve_x) : fragment_x;
    logic [23:0] resolve_dst0;
    logic [39:0] resolve_state0;
    logic [15:0] resolve_meta0;
    logic write_pipe[1:3];
    logic [9:0] level0;
    logic [7:0] brightness0;
    logic tile0, shadow0;
    logic [1:0] table0, condition0;
    logic [7:0] top0, z0, pri0;
    logic address_pending;
    always_comb begin
        address_pending = 1'b0;
        for (int i=0;i<4;i++)
            if (pending[i] && addresses[i]==fragment_x) address_pending=1'b1;
    end
    assign fragment_ready = initialized && !admission_reset && !line_start && !clearing && !resolving &&
                            !address_pending && {1'b0,fragment_x} < (violent ? (AW+1)'(384) : (AW+1)'(WIDTH));
    logic probe_pending;
    always_comb begin
        probe_pending = 1'b0;
        for (int i=0;i<4;i++)
            if (pending[i] && addresses[i]==probe_x) probe_pending=1'b1;
    end
    assign probe_ready = initialized && !admission_reset && !line_start && !clearing && !resolving &&
                         !probe_pending && {1'b0,probe_x} < (violent ? (AW+1)'(384) : (AW+1)'(WIDTH));
    assign stream_ready = initialized && !admission_reset && !line_start && !clearing && !resolving;
    wire resolve_visible=color_q[37] && state_q[35:28]<state_q[23:16];
    // Invisible final candidates perform no palette/RMW command. Keep the
    // memory walk at oneX/clock but avoid artificial pending drain bubbles.
    // The compositor drains before each unique, in-range tile run. Its
    // object fragments use the same X on the probe and admission ports.
    wire input_ready = COMPOSITOR_STREAMS ? (fragment_tile ? stream_ready : probe_ready) : fragment_ready;
    wire accept = ((resolve_issue && resolve_visible) || (fragment_valid && input_ready)) && !reset;
    // synthesis translate_off
    always_ff @(posedge clk)
        if (COMPOSITOR_STREAMS && !reset && fragment_valid && input_ready != fragment_ready)
            $fatal(1,"Compositor stream disagrees with RGB admission");
    // synthesis translate_on
    assign palette_addr = resolving ? color_q[34:24] : fragment_pen;
    assign busy = clearing || (|pending) || resolving;

    function automatic [7:0] shade_channel(input logic [4:0] c,
                                          input logic [8:0] delta,
                                          input logic wrap_color);
        logic signed [9:0] sum;
        logic signed [9:0] displacement;
        // The palette shadow lookup takes RGB15 then expands each 5-bit byte.
        // Pinned dipalette clamps displacement to[-255,255] before wrap.
        // Its own source questions this policy; no silicon claim for-256.
        displacement=delta==9'h100 ? -10'sd255 : $signed({delta[8],delta});
        sum = $signed({2'd0,c,c[4:2]}) + displacement;
        return wrap_color ? sum[7:0] :
               sum<10'sd0 ? 8'd0 : sum>10'sd255 ? 8'd255 : sum[7:0];
    endfunction
    logic [23:0] shadow_rgb;
    logic [8:0] deltas[3];
    logic shadow_allowed, write_allowed;
    logic [39:0] next_state;
    logic [15:0] next_meta;
    function automatic [2:0] source_rank(input logic [2:0] source_id);
        return source_id<3'd4 ? source_id+3'd1 : 3'd0;
    endfunction
    wire foreground_wins = !color_q[37] || pri0<state_q[35:28] ||
        (pri0==state_q[35:28] &&
         ((source0==3'd4 && state_q[38:36]==3'd4) ||
          source_rank(source0)>source_rank(state_q[38:36])));
    wire visible_foreground = foreground_wins && pri0<state_q[23:16];
    wire opaque_wins = pri0<state_q[23:16] ||
        (pri0==state_q[23:16] &&
         ((source0==3'd4 && state_q[27:25]==3'd4) ||
          source_rank(source0)>source_rank(state_q[27:25])));
    always_comb begin
        for (int c=0;c<3;c++)
            deltas[c] = table0==2'd3 ? -9'sd80 : line_delta[4'(table0)*4'd3+4'(c)];
        shadow_allowed = state_q[15:8]>=z0 && state_q[7:0]>pri0;
        if (condition0==2'd1)
            shadow_allowed &= (martial ? state_q[24] : state_q[23:16]!=8'hff) && pri0>state_q[23:16];
        else if (condition0==2'd2)
            shadow_allowed &= (martial ? state_q[24] : state_q[23:16]!=8'hff) && pri0==state_q[23:16];
        // A zero-alpha tile returns before recording topmost. Sprite alpha0
        // culling belongs to drawmode acceptance in the actual sprite caller.
        write_allowed = shadow0 ? shadow_allowed :
                        !(tile0 && !level0[8] && level0[7:0]==8'd0);
        next_state = {16'd0,shadow0 ? {state_q[23:16],z0,pri0} : {top0,state_q[15:0]}};
        next_meta=16'd0;
        if(martial) begin
            next_state=state_q;next_meta=color_q[39:24];
            if(resolve0) begin
                write_allowed=resolve_meta0[13] && resolve_state0[35:28]<resolve_state0[23:16];
                next_state=resolve_state0;next_meta=resolve_meta0;
            end else if(shadow0) begin
                next_state[15:0]={z0,pri0};
            end else if(foreground0) begin
                write_allowed=visible_foreground;
                next_state[35:28]=pri0;next_state[38:36]=source0;
                next_meta={2'd0,1'b1,mix0,pen0};
            end else begin
                write_allowed=opaque_wins;
                next_state[27:25]=source0;next_state[24]=(top0!=8'hff);
                next_state[23:16]=pri0;
            end
        end
        shadow_rgb = {
            shade_channel(dst_q[23:19],deltas[0],line_noclip),
            shade_channel(dst_q[15:11],deltas[1],line_noclip),
            shade_channel(dst_q[7:3],deltas[2],line_noclip)};
    end
    wire blend_valid;
    wire [23:0] blend_rgb;
    pregx_rgb_blend_pipeline blend(
        .clk(clk),.reset(reset || line_start),.valid_in(pending[0]),
        .src(palette_q),.dst(resolve0 ? resolve_dst0 : dst_q),.brightness(brightness0),
        .source_override(shadow0),.override_rgb(shadow_rgb),
        .level(shadow0 ? 10'd255 : level0),
        .is_tile(tile0),.valid_out(blend_valid),.rgb(blend_rgb)
    );
    always_ff @(posedge clk) begin
        if (reset) begin
            bank<=1'b0; clearing<=1'b0; initialized<=1'b0; clear_x<='0; pending<='0;
            resolving<=1'b0;have_foreground<=1'b0;resolve_state<=RP_PRIME;resolve_x<='0;foreground_min<='0;foreground_max<='0;
        end else if (line_start) begin
            bank<=~bank; clearing<=1'b1; initialized<=1'b1; clear_x<='0; pending<='0;
            resolving<=1'b0;have_foreground<=1'b0;resolve_state<=RP_PRIME;
            line_backdrop<=backdrop; line_noclip<=noclip;
            for (int c=0;c<9;c++) line_delta[c]<=shadow_delta[c];
        end else begin
            if(martial && finish && !resolving && !clearing && !(|pending) && have_foreground) begin
                resolving<=1'b1;resolve_state<=RP_PRIME;resolve_x<=foreground_min;
                resolve_next_x<=foreground_min+1'b1;
            end
            if(resolving) case(resolve_state)
                RP_PRIME:resolve_state<=RP_FEED;
                RP_FEED:begin
                    if(resolve_x==foreground_max)resolve_state<=RP_DRAIN;
                    else begin
                        resolve_x<=resolve_next_x;
                        resolve_next_x<=resolve_next_x+1'b1;
                    end
                end
                // A sole pending[3] commits its final RAMwrite on this edge.
                RP_DRAIN:if(!( |pending[2:0]))resolving<=1'b0;
                default:resolve_state<=RP_DRAIN;
            endcase
            // A foreground behind the already-painted opaque winner can
            // never become visible: subsequent opaque priorities only improve.
            // Bound the final pass by accepted visible candidates, not every
            // admitted source fragment (including equal-priority hidden ones).
            if(pending[0] && !resolve0 && martial && foreground0 && !shadow0 && visible_foreground) begin
                if(!have_foreground)begin foreground_min<=addresses[0];foreground_max<=addresses[0];end
                else begin
                    if(addresses[0]<foreground_min)foreground_min<=addresses[0];
                    if(addresses[0]>foreground_max)foreground_max<=addresses[0];
                end
                have_foreground<=1'b1;
            end
            // Only pending[0] consumes this payload on the following edge.
            // Capture even on a bubble: pen classification must not drive
            // the shadow-table register's enable across the sprite/RGB path.
            table0<=fragment_table;
            brightness0<=fragment_brightness;
            pending<={pending[2:0],accept};
            if (clearing) begin
                if (clear_x==(violent ? AW'(383) : AW'(WIDTH-1))) clearing<=1'b0;
                else clear_x<=clear_x+1'b1;
            end
            // Only pending[0] observes this payload. Capture bubbles too,
            // keeping alpha/category classification out of these FF enables.
            // The older payload is consumed on this edge before NBA updates.
            addresses[0]<=resolving ? resolve_x : fragment_x;
            // Storing a Martial foreground changes only metadata. A zero
            // ordinary weight carries the exact destination through the
            // existing blend stages, avoiding a duplicate 24-bit RGB pipe.
            // Final resolve retains precedence and the actual mix command.
            level0<=resolving ? (state_q[38:36]==3'd4 ? object_levels[color_q[36:35]] : mix_levels[color_q[36:35]]) :
                    (martial && fragment_foreground && !fragment_shadow) ? 10'd0 : fragment_level;
            if(resolving)brightness0<=source_brightness[state_q[38:36]<=3'd4 ? state_q[38:36] : 3'd4];
            foreground0<=fragment_foreground;mix0<=fragment_mix;source0<=fragment_source;pen0<=fragment_pen;
            resolve0<=resolving;resolve_dst0<=dst_q;resolve_state0<=state_q;resolve_meta0<=color_q[39:24];
            tile0<=!resolving && fragment_tile; top0<=fragment_toppri;
            shadow0<=!resolving && fragment_shadow;
            condition0<=fragment_condition; z0<=fragment_z; pri0<=fragment_pri;
            if (pending[0]) begin
                addresses[1]<=addresses[0];
                state_pipe[1]<=next_state; write_pipe[1]<=write_allowed;
                meta_pipe[1]<=next_meta;
            end
            for (int i=2;i<4;i++) if(pending[i-1]) begin
                addresses[i]<=addresses[i-1];
                state_pipe[i]<=state_pipe[i-1]; write_pipe[i]<=write_pipe[i-1];
                meta_pipe[i]<=meta_pipe[i-1];
            end
        end
    end
    // The two RAM writes are mutually exclusive and use a single write port.
    // A new line/reset cancels in-flight operations before changing the bank.
    always_ff @(posedge clk) begin
        color0_q<=colors0[bank ? scan_x : read_x];
        color1_q<=colors1[bank ? read_x : scan_x];
        read_bank<=bank;scan_active<=!reset;
        state_q<=state_ram[read_x];
        if (!reset && !line_start) begin
            if (clearing) begin
                if(bank) colors1[clear_x]<={16'd0,line_backdrop};
                else colors0[clear_x]<={16'd0,line_backdrop};
                state_ram[clear_x]<=martial ? {1'b0,3'd7,8'hff,3'd7,1'b0,24'hffffff} : {16'd0,24'hffffff};
            end else if (blend_valid && write_pipe[3]) begin
                if(bank) colors1[addresses[3]]<={meta_pipe[3],blend_rgb};
                else colors0[addresses[3]]<={meta_pipe[3],blend_rgb};
                state_ram[addresses[3]]<=state_pipe[3];
            end
        end
    end
endmodule
`default_nettype wire
