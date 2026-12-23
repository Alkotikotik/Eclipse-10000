//One more interface, hell yeah
//At first i didn't like an idea of having two, like imagine wiring whatever
//will be at the top, prolly UC, to both PORTs. But then i realized that they
//are kinda completely independent of each other, and them being in one port
//would slow both down so thats good
interface DC_PORT;
    logic [0:0]  req, req_awck;
    logic [25:0] req_line;
    logic [4:0]  req_id;

    logic [0:0]  rsp_vld; //rsp my man long time no see
    logic [4:0]  rsp_id;
    //512bit beat is honestly aura
    logic [31:0] bigass_rsp [0:15];

    modport client (
        output req, req_line, req_id,
        input  req_awck, rsp_vld, rsp_id, bigass_rsp
    );

    modport arb (
        input  req, req_line, req_id,
        output req_awck, rsp_vld, rsp_id, bigass_rsp
    );
endinterface
