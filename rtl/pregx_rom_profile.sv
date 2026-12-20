// Private original-image identity, without adding headers or patching ROMs.
// CRC constants bind exact host SHA-verified private memory images.
// Early profile after byte255 precedes every profile-dependent image region;
// valid remains low until an ordered complete image and its CRC are accepted.
`default_nettype none
module pregx_rom_profile (
    input  logic        clk,
    input  logic        dl_we,       // actual gaia_mem port: sample rising edge
    input  logic [24:0] dl_addr,
    input  logic  [7:0] dl_data,
    output logic        violent,
    output logic        mystic,
    output logic        metam,
    output logic        martial,
    output logic        maulers,
    output logic        identified,
    output logic        valid,
    output logic        begin_image
);
    localparam logic [31:0] GAIA_PREFIX = 32'hb3464cae;
    localparam logic [31:0] MYSTIC_PREFIX = 32'hc821c2b6;
    localparam logic [31:0] METAM_PREFIX = 32'hf84f8701;
    localparam logic [31:0] METAM_CRC = 32'hf5fbec54;
    localparam logic [31:0] MAULERS_PREFIX = 32'h26841f51;
    localparam logic [31:0] MAULERS_CRC = 32'h671998ef;
    localparam logic [24:0] MAULERS_LAST = 25'h14c007f;
    localparam logic [24:0] METAM_LAST = 25'h128007f;
    localparam logic [31:0] GAIA_CRC = 32'h13ba3e74;
    localparam logic [31:0] MYSTIC_CRC = 32'h4c82bad4;
    localparam logic [24:0] GAIA_LAST = 25'h136007f;
    localparam logic [24:0] MYSTIC_LAST = 25'h0dc007f;
    logic we_d;
    logic gaia;
    logic ordered;
    logic [31:0] crc;
    logic [24:0] next_addr;
    initial begin
        gaia=1'b0;
        violent=1'b0; mystic=1'b0; metam=1'b0; martial=1'b0; maulers=1'b0; identified=1'b0; valid=1'b0;
        we_d=1'b0; ordered=1'b0; crc=32'hffffffff; next_addr=25'd0;
    end
    wire byte_we = dl_we && !we_d;
    // Separate the wide address decode from the late loader byte strobe.
    // Accepted-byte and first-prefix pulse edges remain identical.
    (* keep *) wire image_address_zero = dl_addr == 25'd0;
    assign begin_image = byte_we && image_address_zero;
    function automatic logic [31:0] advance(input logic [31:0] c, input logic [7:0] d);
        logic [31:0] v;
        v = c ^ {24'd0,d};
        for (int i=0;i<8;i++) v = (v >> 1) ^ (v[0] ? 32'hedb88320 : 32'd0);
        return v;
    endfunction
    // A reflected CRC byte step is invertible. Move fixed-target decode
    // before its eight XOR stages; only an8-bit XOR/compare depends on dl_data.
    // Every call below has a constant target; no state or extra clock is added.
    function automatic logic [31:0] crc_preimage(input logic [31:0] target);
        logic [31:0] v;
        v = target;
        for (int i=0;i<8;i++) v = v[31] ? ((v ^ 32'hedb88320) << 1) | 32'd1 : (v << 1);
        return v;
    endfunction
    function automatic logic crc_matches(input logic [31:0] c, input logic [7:0] d, input logic [31:0] pre);
        return (c[31:8] == pre[31:8]) && ((c[7:0] ^ d) == pre[7:0]);
    endfunction
    wire [31:0] crc_next = advance(crc,dl_data);
    wire maulers_prefix = crc_matches(crc,dl_data,crc_preimage(~MAULERS_PREFIX));
    wire gaia_prefix = crc_matches(crc,dl_data,crc_preimage(~GAIA_PREFIX));
    always_ff @(posedge clk) begin
        we_d <= dl_we;
        if (byte_we) begin
            valid <= 1'b0;
            if (dl_addr == 25'd0) begin
                crc <= advance(32'hffffffff,dl_data);
                next_addr <= 25'd1;
                ordered <= 1'b1;
                identified <= 1'b0;
                // Keep the last profile until a new prefix is known. All
                // machine consumers must already be reset by valid=0.
            end else begin
                crc <= crc_next;
                next_addr <= dl_addr + 25'd1;
                if (dl_addr != next_addr) ordered <= 1'b0;
                if (ordered && dl_addr == next_addr) begin
                    if (dl_addr == 25'd255) begin
                        identified <= gaia_prefix || (crc_matches(crc,dl_data,crc_preimage(~MYSTIC_PREFIX))) || (crc_matches(crc,dl_data,crc_preimage(~32'he59535d0))) || (crc_matches(crc,dl_data,crc_preimage(~METAM_PREFIX))) || crc_matches(crc,dl_data,crc_preimage(~32'hc51cf3c7)) || maulers_prefix;
                        gaia <= gaia_prefix;
                        maulers <= maulers_prefix;
                        martial <= crc_matches(crc,dl_data,crc_preimage(~32'hc51cf3c7));
                        metam <= crc_matches(crc,dl_data,crc_preimage(~METAM_PREFIX));
                        violent <= (crc_matches(crc,dl_data,crc_preimage(~32'he59535d0)));
                        if (crc_matches(crc,dl_data,crc_preimage(~32'he59535d0))) mystic<=1'b0;
                        else if (crc_matches(crc,dl_data,crc_preimage(~MYSTIC_PREFIX))) mystic <= 1'b1;
                        else if (gaia_prefix) mystic <= 1'b0;
                        else if (crc_matches(crc,dl_data,crc_preimage(~METAM_PREFIX))) mystic <= 1'b0;
                        else if (crc_matches(crc,dl_data,crc_preimage(~32'hc51cf3c7))) mystic <= 1'b0;
                        else if (maulers_prefix) mystic <= 1'b0;
                    end
                    // A qualified prefix selects exactly one profile. Use
                    // the registered positive decodes directly at the trailer.
                    valid <= identified &&
                        ((gaia    && dl_addr == GAIA_LAST    && crc_matches(crc,dl_data,crc_preimage(~GAIA_CRC))) ||
                         (mystic  && dl_addr == MYSTIC_LAST  && crc_matches(crc,dl_data,crc_preimage(~MYSTIC_CRC))) ||
                         (violent && dl_addr == 25'h124007f && crc_matches(crc,dl_data,crc_preimage(~32'h14849de9))) ||
                         (metam   && dl_addr == METAM_LAST   && crc_matches(crc,dl_data,crc_preimage(~METAM_CRC))) ||
                         (martial && dl_addr == 25'h12c007f && crc_matches(crc,dl_data,crc_preimage(~32'hf4ba249e))) ||
                         (maulers && dl_addr == MAULERS_LAST && crc_matches(crc,dl_data,crc_preimage(~MAULERS_CRC))));
                end
            end
        end
    end
endmodule
`default_nettype wire
