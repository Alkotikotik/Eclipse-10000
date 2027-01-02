module tb;
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    //longass command:
    //*erilator --binary --timing -j 0 --x-initial 0 --timescale 1ps/1ps -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-IEEEMAYDEPRECATE -Wno-COMBDLY -Wno-SPECIFYIGN -Wno-UNOPTFLAT --top-module tb --Mdir /tmp/atom IC_PORT.sv DC_PORT.sv GUCH.sv XMU_M.sv XMU_T.sv SAM.sv IC.sv COAL.sv ARNA.sv DC.sv ATOM.sv ~/Apps/Xilinx/2026.2/data/verilog/src/verilator/DSP48E1.v tbs/ATOM_tb.sv && /tmp/atom/Vtb
    //**rilator needs dsp sim bc it has to idea what is it, and xilinx kindly
    //provide it

    logic        MM_KURV_new = 0, MM_UNIF_new = 0, MM_CODE_new = 0, MM_new_lch = 0, MM_DC_clr = 0, UC_rdy = 1;
    logic [71:0] MM_KURV_data [0:1] = '{default: 0};
    logic [23:0] MM_KURV_CONF = 0;
    logic [4:0]  MM_UNIF_addr = 0, MM_ARNA_size = 4;
    logic [31:0] MM_UNIF_data = 0, MM_ln = 0;
    logic [25:0] MM_CODE_data = 0;
    logic [22:0] MM_PC_lch = 0;
    logic [15:0] MM_lch_msk = 16'hFFFF;
    logic        MM_lch_awck, MM_SAM_chillin;

    IC_PORT IC_UC();
    DC_PORT DC_UC();

    ATOM dut (.*, .cyc_line(), .COAL_vld(), .COAL_lmsk(), .COAL_we(), .COAL_data(), .COAL_addrlo(), .COAL_last(),
            .COAL_op(), .COAL_PACK(), .COAL_rd(), .COAL_slot(), .COAL_memsz());


    logic [31:0] UC_code [0:4095] = '{default: 32'hAC000000};
    logic [25:0] IC_line;
    logic [4:0]  IC_id;
    logic [30:0] IC_q [$];
    assign IC_UC.req_awck = 1'b1;
    always @(posedge clk) begin : FAKE_IC_Q
        if (IC_UC.req) begin
            IC_q.push_back({IC_UC.req_id, IC_UC.req_line});
            $display("cyc=%4t IC req  line=%0h id=%0d", $time / 10, IC_UC.req_line, IC_UC.req_id);
        end
    end : FAKE_IC_Q

    //ofc some shenanigans for IC ofc bc i thought i would directly speak to EMI
    //dude
    initial begin : FAKE_IC
        IC_UC.rsp_vld  = 0;
        IC_UC.rsp_last = 0;
        forever begin
            @(negedge clk);
            if (IC_q.size() > 0) begin
                {IC_id, IC_line} = IC_q.pop_front();
                repeat ($urandom_range(5, 10)) @(negedge clk);
                $display("cyc=%4t IC rsp  line=%0h id=%0d", $time / 10, IC_line, IC_id);
                IC_line = IC_line - MM_CODE_data;
                for (int i = 0; i < 8; i++) begin
                    IC_UC.rsp_vld  = 1;
                    IC_UC.rsp_id   = IC_id;
                    IC_UC.rsp_beat = 3'(i);
                    IC_UC.rsp_last = i == 7;
                    IC_UC.rsp_data = {UC_code[{IC_line[7:0], 3'(i), 1'b0}], UC_code[{IC_line[7:0], 3'(i), 1'b1}]};
                    @(negedge clk);
                end
                IC_UC.rsp_vld  = 0;
                IC_UC.rsp_last = 0;
            end
        end
    end : FAKE_IC

    logic [25:0] UC_line;
    logic [4:0]  UC_id;
    logic [30:0] UC_q [$];
    assign DC_UC.req_awck = 1'b1;
    always @(posedge clk) begin : FAKE_UC_Q
        if (DC_UC.req) begin
            UC_q.push_back({DC_UC.req_id, DC_UC.req_line});
            $display("cyc=%4t DC req  line=%0h id=%0d", $time / 10, DC_UC.req_line, DC_UC.req_id);
        end
    end : FAKE_UC_Q

    initial begin : FAKE_UC
        DC_UC.rsp_vld = 0;
        forever begin
            @(negedge clk);
            DC_UC.rsp_vld = 0;
            if (UC_q.size() > 0) begin
                {UC_id, UC_line} = UC_q.pop_front();
                repeat ($urandom_range(5, 10)) @(negedge clk);
                DC_UC.rsp_vld = 1;
                DC_UC.rsp_id  = UC_id;
                for (int i = 0; i < 16; i++) begin
                    DC_UC.bigass_rsp[i] = {2'b0, UC_line, 4'(i)} + 666;
                end
                $display("t=%4t DC rsp  line=%0h id=%0d", $time, UC_line, UC_id);
            end
        end
    end : FAKE_UC

    //ofc i cant' just print first reg
    logic [33:0] rw [0:15][0:511];
    genvar lane, addr;
    generate
        for (lane = 0; lane < 16; lane++) begin : PEEK_LANE
            for (addr = 0; addr < 512; addr++) begin : PEEK_ADDR
                assign rw[lane][addr] = dut.ma_man.LANE[lane].BANK[0].RF[addr];
            end : PEEK_ADDR
        end : PEEK_LANE
    endgenerate

    task print_rw(input logic [3:0] num);
        for (int p = 0; p < 32; p++) begin
            $write("rw%0d PACK %2d:", num, p);
            for (int l = 0; l < 16; l++) begin
                $write(" %h", rw[l][{5'(p), num}][31:0]);
            end
            $write("\n");
        end
    endtask

    always @(negedge clk) begin
        $display("%b", dut.ma_man.LCH_free);
    end

    initial begin
        //hopefully i wouldn't need waveforms for this...
        repeat (16) @(negedge clk);
            rst_n = 1;

        repeat (17) @(negedge clk);
            MM_new_lch   = 1'b1;
            MM_PC_lch    = 16'head;

            MM_CODE_new  = 1'b1;
            MM_CODE_data = 16'haa;

            MM_DC_clr = 1'b1;

            //Ill prolly update assembler for this soon
            UC_code['head + 0] = {3'b110, 6'd0, 6'd63, 16'd5 , 1'b1};
            UC_code['head + 1] = {3'b110, 6'd1, 6'd63, 16'd20, 1'b1};
            UC_code['head + 2] = {3'b110, 6'd2, 6'd63, 16'd3 , 1'b1};

            UC_code['head + 3] = {3'b100, 6'd0, 6'd0, 6'd63, 6'b010000, 5'b10000};
            UC_code['head + 4] = {3'b100, 6'd1, 6'd1, 6'd63, 6'b010000, 5'b10000};
            UC_code['head + 5] = {3'b100, 6'd2, 6'd2, 6'd63, 6'b010000, 5'b10000};

            UC_code['head + 6] = {3'b000, 6'd0, 6'd0, 6'd1, 6'd2, 5'h0};

            UC_code['head + 7] = {3'b100, 6'd0, 6'd0, 6'd63, 6'b010111, 5'b10000};
        repeat (18) @(negedge clk)
            MM_CODE_new = 1'b0;
            MM_DC_clr   = 1'b0;

            if (MM_lch_awck) begin
                $display("Thats a progress");
            end else begin
                $display("ALERT ALERT");
            end
        repeat (19) @(negedge clk);
            MM_new_lch = 1'b0;
        repeat (1024) @(negedge clk);
            print_rw(4'd0);
        $finish;
    end

endmodule
