// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

contract Campaign_funds {

    address public auditor;
    address public donor;
    uint public nextRequestId;

    struct ReleaseRequest {
        address payable recipient;
        uint256 amount;
        bool approved;
        bool paid;
    }

    mapping(address=> uint256) public donations;
    mapping(address=>uint256) public releaseRequest;

    event Donation(address indexed donor, uint256 amount, uint256 timestamp); // donation event
    event ReleaseRequested(uint256 indexed requestId, address indexed recipient, uint256 amount);
    event Released(uint indexed requiredId, address indexed recipient, uint256 amount, uint256 timestamp); // Funds sent to organizer
    
    modifier approvedAuditor(){
        require(msg.sender == auditor, "Caller must be an approved auditor");
    }

    constructor(address _auditor, address _recipient){
        require(_auditor != address(0), "invalid address");
        auditor = _auditor;
    }


    function donate() public payable { // enable donors to send funds to compaign
        require(msg.value > 0, "Send amount greater than 0");
        donations[msg.sender] += msg.value;
        emit Donation(msg.sender, msg.value, block.timestamp);
    }

    function requestPayout() public payable { // request payout - organizer
        
    }

    function getBalance() public view returns (uint256){ // view campaign balance
        return address(this).balance;
    }
}