module tb;
    //okay imma be crystal honest right here, i used to just ask claude to
    //write a tbs and test modules for me so yeah i am guilty of that. But
    //i will try to write tbs myself from that point on
    //Command
    //***ilator --binary --timing --trace -Wno-fatal -Wno-lint -Wno-style --top-module tb --Mdir /tmp/coal DC_PORT.sv ARNA.sv DC.sv COAL.sv tbs/COAL_tb.sv && /tmp/coal/Vtb
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic [31:0] ras [0:15];
    logic [12:0] imm13;
    logic [15:0] mem_msk;
    logic [2:0]  mem_op = 3'b111;
    logic [33:0] mem_data [0:15];

    logic [4:0]  mem_PACK;
    logic [5:0]  mem_rd;
    logic [1:0]  mem_slot;
    logic [0:0]  new_mem;
    logic [1:0]  mem_size = 2'd0;

    logic [15:0] served;
    logic Q_Q_full;
    logic bad_stack, bad_heap;

    logic COAL_awck; //for now
    assign COAL_awck = ARNA_awck | DC_awck;
    logic [25:0] cyc_line;

    logic COAL_vld;
    logic [15:0] COAL_lmsk;
    logic [3:0]  COAL_addrlo [0:15];
    logic COAL_last;
    logic [2:0]  COAL_op;
    logic [33:0] COAL_data [0:15];
    logic [4:0]  COAL_PACK;
    logic [5:0]  COAL_rd;
    logic [1:0]  COAL_slot;
    logic [1:0]  COAL_memsz;
    logic [15:0] COAL_we;

    logic [4:0]  ARNA_size = 5'd4;
    logic ARNA_awck;
    logic [33:0] ARNA_rdata [0:15];

    logic DC_awck, DC_miss;
    logic [4:0] DC_ms;
    logic SCAGA1_rply;
    logic [4:0] SCAGA1_slot;
    logic [4:0] RPLY_slot;
    logic [25:0] SCAGA0_line;
    logic COAL_isDC;
    logic [1:0] SCAGA1_beat;
    logic beat_more;
    logic DC_clr = 0;
    logic [31:0] DC_out [0:15];
    DC_PORT UC();

    logic GA_vld;
    logic [15:0] GA_lmsk;
    logic [33:0] GA_data [0:15];
    logic GA_last;
    logic [5:0]  GA_row;
    logic [4:0]  GA_PACK;
    logic [5:0]  GA_rd;
    logic [1:0]  GA_slot;
    logic [4:0]  DLY2_PACK;
    logic [1:0]  DLY2_slot;

    COAL dut(.*);
    //nice connect
    ARNA arna(.cyc_line(cyc_line[8:0]), .COAL_op(COAL_op[1:0]), .*);
    //straight to the DC too
    DC dc(.*);

    logic [1:0] DC_dly = 0;
    always @(negedge clk) begin
        if (COAL_vld & DC_awck) begin
            $display("t=%4t DC row  line=%0d set=%0d tag=%0d hit0=%b hit1=%b raddr=%0d", $time, cyc_line, cyc_line[7:0], cyc_line[25:8], dc.hit0, dc.hit1, dc.raddr);
        end
        if (DC_dly[0]) $display("t=%4t DC miss=%b", $time, DC_miss);
        if (DC_dly[1]) $display("t=%4t DC out  w0=%h w15=%h", $time, DC_out[0], DC_out[15]);
        DC_dly = {DC_dly[0], COAL_vld & DC_awck};
        if (dc.RPLY_vld) $display("t=%4t RPLY    line=%0d slot=%0d", $time, dc.RPLY_line, dc.RPLY_slot);
        if (GA_vld) begin
            $write("t=%4t GA      last=%b lmsk=%b data-666:", $time, GA_last, GA_lmsk);
            for (int i = 0; i < 16; i++) begin
                if (GA_lmsk[i]) $write(" [%0d]=%0d", i, GA_data[i] - 666);
            end
            $write("\n");
        end
    end

    //just a nice and simple fake UC
    //req just needs to be pulsed btw
    logic [25:0] UC_line;
    logic [4:0]  UC_id;
    logic [30:0] UC_q [$];
    assign UC.req_awck = 1'b1;
    always @(posedge clk) begin : FAKE_UC_Q
        if (UC.req) begin
            UC_q.push_back({UC.req_id, UC.req_line});
            $display("t=%4t UC req  line=%0d id=%0d", $time, UC.req_line, UC.req_id);
        end
    end : FAKE_UC_Q

    initial begin : FAKE_UC
        UC.rsp_vld = 0;
        forever begin
            @(negedge clk);
            UC.rsp_vld = 0;
            if (UC_q.size() > 0) begin
                {UC_id, UC_line} = UC_q.pop_front();
                repeat ($urandom_range(5, 10)) @(negedge clk);
                UC.rsp_vld = 1;
                UC.rsp_id  = UC_id;
                for (int i = 0; i < 16; i++) begin
                    UC.bigass_rsp[i] = {2'b0, UC_line, 4'(i)} + 666;
                end
                $display("t=%4t UC rsp  line=%0d id=%0d", $time, UC_line, UC_id);
            end
        end
    end : FAKE_UC

    logic [15:0] got;
    always @(negedge clk) begin
        if (COAL_vld) begin
            $display("t=%4t got=%b", $time, got | COAL_lmsk);
            got = COAL_last ? 16'h0 : got | COAL_lmsk;
        end
    end

    initial begin
        $dumpfile("/tmp/wave.vcd"); //i love /tmp
        $dumpvars;

        repeat (3) @(negedge clk);
            rst_n = 1;
            @(negedge clk);
            for (int i = 0; i < 12; i++) begin
                ras[i] = 67 * (i/4) + 1000;
            end
            imm13 = 228;
            mem_msk = 12'hABC;

            new_mem = 1;
            @(negedge clk);
            new_mem = 0;

        repeat (16) @(negedge clk);
            @(negedge clk);
            for (int i = 0; i < 12; i++) begin
                ras[i] = i * 56;
            end
            imm13 = 472;
            mem_msk = 12'hFFF;

            new_mem = 1;
            @(negedge clk);
            new_mem = 0;
        repeat (300) @(negedge clk);
        $finish;

    end
endmodule
