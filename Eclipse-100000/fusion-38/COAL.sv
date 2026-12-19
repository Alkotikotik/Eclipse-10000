module COAL (
    //COAL - Coalescer
    //Coalescer that takes addresses from 12 lanes and produces row numberf
    //from them, the pipeline looks like that
    //               [- DC
    //SAM -> COAL -> [- ARNA
    //               [- UC/PCIe (more on UC later)
    //Also i really love coal, i remember buying 40kg bag of coke, which also
    //a funny story, i saw a thumbnail of someone making coke forge and i was
    //like holy shit. Then i watched a video and there was no coke there, only
    //coal lmao. Anyways i bought those 40kg of coke and i was fueling my
    //forge with it and dude it was a disaster, first of all it needed like
    //1000C to start burning so i had to use regular charcoal too, and second
    //it was like fully contaminated with sulfur and other nasty stuff, it
    //smelled horrible and it was horrible to breath it so i tried not to do it.
    //Anyways inputs
    input logic clk,
    input logic rst_n,

    //remember that store/loads are ra + imm14, imma add them here
    input logic [31:0] ras [0:11],
    input logic [13:0] imm14,
    input logic [11:0] mem_msk,
    input logic [1:0]  mem_op, //DC/ARNA/UC/PCIe
    input logic [31:0] mem_data [0:11], //for stores

    input logic [4:0]  mem_PACK,
    input logic [5:0]  mem_rd,
);

    //=> ADDR (Adder of Address) <=//
    //peak name honestly
    logic [31:0] ADDR_addr [11:0];
    always_comb begin : ADDR
        for (int a = 0; a < 12; a++) begin
            ADDR_addr[a] = ras[a] + {18{imm14[13]}, imm14[12:0]};
        end
    end : ADDR

    //=> CMP (Compare) <=//
    //Compare all the addresses to potentially merge them, i gtg unfortunately
    //tho

endmodule
